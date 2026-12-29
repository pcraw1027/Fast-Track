module Domains
  module CroupierCore
    # Scan Aggregate Report: shows how scans are concentrated by user, date and address.
    #
    #   report = ScanAggregateReport.new([2, 25], start_date: Date.new(2026, 1, 1), end_date: Date.new(2026, 9, 30))
    #   report.sections.each do |section|        # one per user, in the order entered
    #     section.days.each do |day|             # dates with MIN_SCANS_PER_DAY or more scans
    #       day.batches.each { |batch| ... }     # runs of consecutive scans at the same address
    #     end
    #   end
    #
    # Rules
    # - All scans are read unless scan_mode (a key of Scan.scan_modes) is given; then only
    #   those scans are read, and the per-date minimum and the batches use only them.
    # - Each user is processed on their own; scans are never mixed across users.
    # - A date is a whole day in the app's time zone (config.time_zone).
    # - Dates with fewer than MIN_SCANS_PER_DAY scans are left out.
    # - Times and order come from created_at, the actual time the scan was saved.
    # - Within a date, scans are taken in time order and a new batch starts whenever the
    #   address changes. Only the address field is used, not lat/lng. A blank address
    #   counts as null, and each run of null-address scans is its own batch. Returning to
    #   an address later in the day starts a new batch.
    class ScanAggregateReport
      MIN_SCANS_PER_DAY = 6
      MAX_USERS = 25

      # The date a scan belongs to. scan_date can be empty, so fall back to created_at.
      SCAN_DAY_SOURCE = "COALESCE(scans.scan_date, scans.created_at)".freeze

      # The actual time of a scan. scan_date is saved as a date only (midnight),
      # so the real time of day comes from created_at.
      SCANNED_AT = "scans.created_at".freeze

      Section = Struct.new(:user_id, :days, :skipped_days, :skipped_scans) do
        def scans_count
          days.sum(&:scans_count)
        end

        def batches_count
          days.sum { |day| day.batches.size }
        end
      end

      Day = Struct.new(:date, :batches) do
        def scans_count
          batches.sum(&:scans_count)
        end

        def first_scan_at
          batches.first.first_scan_at
        end

        def last_scan_at
          batches.last.last_scan_at
        end

        def null_address_scans
          batches.select(&:null_address?).sum(&:scans_count)
        end
      end

      Batch = Struct.new(:first_scan_id, :last_scan_id, :first_scan_at, :last_scan_at, :scans_count, :address) do
        def null_address?
          address.nil?
        end
      end

      attr_reader :user_ids, :start_date, :end_date, :scan_mode

      def initialize(user_ids, start_date: nil, end_date: nil, scan_mode: nil)
        @user_ids = Array(user_ids).map(&:to_i).uniq
        @start_date = start_date
        @end_date = end_date
        @scan_mode = scan_mode.presence
      end

      def date_filtered?
        start_date.present? || end_date.present?
      end

      # One section per user, in the order the IDs were entered
      def sections
        @sections ||= begin
          batches = batch_rows.group_by(&:user_id)
          counts = day_counts.group_by(&:user_id)

          user_ids.map do |user_id|
            days = (batches[user_id] || []).group_by(&:day).map do |date, rows|
              Day.new(date, rows.map { |row| to_batch(row) })
            end
            skipped = (counts[user_id] || []).select { |row| row.scans_count < MIN_SCANS_PER_DAY }
            Section.new(user_id, days, skipped.size, skipped.sum(&:scans_count))
          end
        end
      end

      private

      # Scans for the users in the date range, with the values the report needs.
      # reorder(nil) drops any default sort on Scan; any default filter still applies.
      def base_scans
        scope = Scan.where(user_id: user_ids).reorder(nil)
        scope = scope.where(scan_mode: scan_mode) if scan_mode
        scope = scope.where("#{day_sql} >= ?", start_date) if start_date
        scope = scope.where("#{day_sql} <= ?", end_date) if end_date
        scope.select(
          "scans.id",
          "scans.user_id",
          "#{SCANNED_AT} AS scanned_at",
          "NULLIF(BTRIM(scans.address), '') AS batch_address",
          "#{day_sql} AS day"
        )
      end

      # Scans per user per date, including dates that are too small to show
      def day_counts
        Scan.find_by_sql(<<~SQL)
          SELECT user_id, day, COUNT(*) AS scans_count
          FROM (#{base_scans.to_sql}) base
          GROUP BY user_id, day
        SQL
      end

      # One row per batch. Uses the "gaps and islands" method: flag each scan whose address
      # differs from the previous scan's on the same date, then number the batches with a
      # running total of those flags.
      def batch_rows
        return [] if user_ids.empty?

        Scan.find_by_sql(<<~SQL)
          WITH base AS (#{base_scans.to_sql}),
          kept AS (
            SELECT * FROM (
              SELECT base.*, COUNT(*) OVER (PARTITION BY user_id, day) AS day_scans
              FROM base
            ) counted
            WHERE day_scans >= #{MIN_SCANS_PER_DAY.to_i}
          ),
          flagged AS (
            SELECT kept.*,
                   CASE WHEN batch_address IS DISTINCT FROM
                             LAG(batch_address) OVER (PARTITION BY user_id, day ORDER BY scanned_at, id)
                        THEN 1 ELSE 0 END AS address_changed
            FROM kept
          ),
          numbered AS (
            SELECT flagged.*,
                   SUM(address_changed) OVER (PARTITION BY user_id, day ORDER BY scanned_at, id) AS batch_number
            FROM flagged
          )
          SELECT user_id, day, batch_number,
                 MIN(batch_address) AS batch_address,
                 (ARRAY_AGG(id ORDER BY scanned_at, id))[1] AS first_scan_id,
                 (ARRAY_AGG(id ORDER BY scanned_at DESC, id DESC))[1] AS last_scan_id,
                 MIN(scanned_at) AS first_scan_at,
                 MAX(scanned_at) AS last_scan_at,
                 COUNT(*) AS scans_count
          FROM numbered
          GROUP BY user_id, day, batch_number
          ORDER BY user_id, day, batch_number
        SQL
      end

      def to_batch(row)
        Batch.new(
          row.first_scan_id,
          row.last_scan_id,
          as_app_time(row.first_scan_at),
          as_app_time(row.last_scan_at),
          row.scans_count,
          row.batch_address
        )
      end

      # The computed times come back without a zone; they are UTC like the columns they came from
      def as_app_time(value)
        value = Time.find_zone("UTC").parse(value) if value.is_a?(String)
        value.in_time_zone
      end

      # Times are stored in UTC, so convert before taking the date
      def day_sql
        zone = Scan.connection.quote(Time.zone.tzinfo.name)
        "(#{SCAN_DAY_SOURCE} AT TIME ZONE 'UTC' AT TIME ZONE #{zone})::date"
      end
    end
  end
end