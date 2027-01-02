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
    # - Each page holds BATCHES_PER_PAGE batches. A user or a date with many batches can run over
    #   several pages; its totals always cover the whole user or date. Users with nothing to
    #   show are listed on page 1.
    class ScanAggregateReport
      MIN_SCANS_PER_DAY = 6
      MAX_USERS = 25
      BATCHES_PER_PAGE = 15

      # The date a scan belongs to. scan_date can be empty, so fall back to created_at.
      SCAN_DAY_SOURCE = "COALESCE(scans.scan_date, scans.created_at)".freeze

      # The actual time of a scan. scan_date is saved as a date only (midnight),
      # so the real time of day comes from created_at.
      SCANNED_AT = "scans.created_at".freeze

      # One user. days holds only the dates on the current page; the counts cover all pages.
      Section = Struct.new(:user_id, :days, :scans_count, :dates_count, :batches_count, :skipped_days, :skipped_scans)

      # One date. batches holds only the batches on the current page, and offset is how many of
      # the date's batches are on earlier pages. Everything else covers the whole date.
      Day = Struct.new(:date, :batches, :offset, :total_batches, :scans_count, :null_address_scans,
                       :first_scan_at, :last_scan_at) do
        def split?
          batches.size < total_batches
        end

        def first_position
          offset + 1
        end

        def last_position
          offset + batches.size
        end
      end

      Batch = Struct.new(:first_scan_id, :last_scan_id, :first_scan_at, :last_scan_at, :scans_count, :address) do
        def null_address?
          address.nil?
        end
      end

      attr_reader :user_ids, :start_date, :end_date, :scan_mode

      def initialize(user_ids, page: 1, start_date: nil, end_date: nil, scan_mode: nil)
        @user_ids = Array(user_ids).map(&:to_i).uniq
        @requested_page = [page.to_i, 1].max
        @start_date = start_date
        @end_date = end_date
        @scan_mode = scan_mode.presence
      end

      def date_filtered?
        start_date.present? || end_date.present?
      end

      # The users on this page, in the order the IDs were entered
      def sections
        @sections ||= begin
          slices = day_slices
          batches = batch_rows(slices).group_by { |row| [row.user_id, row.day] }
          days = slices.map { |slice| [slice[:summary].user_id, to_day(slice, batches)] }.group_by(&:first)

          user_ids.filter_map do |user_id|
            shown = shown_by_user[user_id] || []
            next unless days.key?(user_id) || (page == 1 && shown.empty?)

            skipped = skipped_by_user[user_id] || []
            Section.new(
              user_id,
              (days[user_id] || []).map(&:last),
              shown.sum(&:scans_count),
              shown.size,
              shown.sum(&:batches_count),
              skipped.size,
              skipped.sum(&:scans_count)
            )
          end
        end
      end

      # The current page number. A number past the end gives the last page.
      def page
        [@requested_page, total_pages].min
      end

      def total_pages
        [(total_batches / BATCHES_PER_PAGE.to_f).ceil, 1].max
      end

      # Batches on all pages together
      def total_batches
        shown_by_user.values.flatten.sum(&:batches_count)
      end

      # For the will_paginate view helper
      def pagination
        WillPaginate::Collection.new(page, BATCHES_PER_PAGE, total_batches)
      end

      private

      # Scans for the users in the date range, with the values the report needs.
      # reorder(nil) drops any default sort on Scan; any default filter still applies.
      def base_scans
        scope = Scan.where(user_id: user_ids).where.not(created_at: nil).reorder(nil)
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

      # Dates with enough scans to show, as { user_id => [summary, ...] }, oldest date first
      def shown_by_user
        @shown_by_user ||= day_summaries.reject { |row| row.scans_count < MIN_SCANS_PER_DAY }.group_by(&:user_id)
      end

      def skipped_by_user
        @skipped_by_user ||= day_summaries.select { |row| row.scans_count < MIN_SCANS_PER_DAY }.group_by(&:user_id)
      end

      # Which part of which dates falls on this page
      def day_slices
        page_start = (page - 1) * BATCHES_PER_PAGE
        page_end = page_start + BATCHES_PER_PAGE
        position = 0

        user_ids.flat_map { |user_id| shown_by_user[user_id] || [] }.filter_map do |summary|
          from = [page_start - position, 0].max
          to = [page_end - position, summary.batches_count].min
          position += summary.batches_count
          { summary: summary, offset: from, limit: to - from } if from < to
        end
      end

      # Flags each scan that starts a new batch: the first scan of a date, and each scan whose
      # address differs from the previous scan's on the same date.
      def flagged_sql(scans)
        <<~SQL
          SELECT base.*,
                 CASE WHEN LAG(id) OVER scans_in_order IS NULL
                        OR batch_address IS DISTINCT FROM LAG(batch_address) OVER scans_in_order
                      THEN 1 ELSE 0 END AS starts_batch
          FROM (#{scans.to_sql}) base
          WINDOW scans_in_order AS (PARTITION BY user_id, day ORDER BY scanned_at, id)
        SQL
      end

      # One row of totals per user per date, including dates that are too small to show
      def day_summaries
        return [] if user_ids.empty?

        @day_summaries ||= Scan.find_by_sql(<<~SQL)
          SELECT user_id, day,
                 COUNT(*) AS scans_count,
                 SUM(starts_batch) AS batches_count,
                 COUNT(*) FILTER (WHERE batch_address IS NULL) AS null_address_scans,
                 MIN(scanned_at) AS first_scan_at,
                 MAX(scanned_at) AS last_scan_at
          FROM (#{flagged_sql(base_scans)}) flagged
          GROUP BY user_id, day
          ORDER BY user_id, day
        SQL
      end

      # One row per batch, for the dates on this page only. Uses the "gaps and islands" method:
      # a running total of the flags numbers the batches within each date.
      def batch_rows(slices)
        return [] if slices.empty?

        Scan.find_by_sql(<<~SQL)
          WITH numbered AS (
            SELECT flagged.*,
                   SUM(starts_batch) OVER (PARTITION BY user_id, day ORDER BY scanned_at, id) AS batch_number
            FROM (#{flagged_sql(scans_on(slices))}) flagged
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

      # The scans on this page's dates
      def scans_on(slices)
        slices
          .group_by { |slice| slice[:summary].user_id }
          .map { |user_id, rows| base_scans.where(user_id: user_id).where("#{day_sql} IN (?)", rows.map { |row| row[:summary].day }) }
          .reduce(:or)
      end

      def to_day(slice, batches)
        summary = slice[:summary]
        rows = batches.fetch([summary.user_id, summary.day], [])[slice[:offset], slice[:limit]] || []
        Day.new(
          summary.day,
          rows.map { |row| to_batch(row) },
          slice[:offset],
          summary.batches_count,
          summary.scans_count,
          summary.null_address_scans,
          as_app_time(summary.first_scan_at),
          as_app_time(summary.last_scan_at)
        )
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