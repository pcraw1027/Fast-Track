module Domains
  module CroupierCore
    # One user's scans, split by day and then by location within each day.
    #
    #   report = ScanDayReport.new(25, start_date: Date.new(2026, 12, 1), end_date: Date.current)
    #   report.days.each { |day| day.date; day.locations.each(&:products) }
    #
    # Days follow the app's time zone (config.time_zone). Days with fewer than
    # MIN_SCANS_PER_DAY scans in total are left out. Leave either date nil for no limit on that side.
    #
    # Pass scan_mode (a key of Scan.scan_modes, such as "barcode_ninja") to read only those scans.
    # Leave it nil for all scans. The per-day minimum counts only the scans that are read.
    #
    # Everything (the day a scan falls on, the date filter, the times and the order) uses
    # created_at, the actual time the scan was saved. scan_date is not used: it holds only a
    # date (midnight), and mixing the two columns made days and times disagree.
    class ScanDayReport
      MIN_SCANS_PER_DAY = 5
      DAYS_PER_PAGE = 10

      SCANNED_AT = "scans.created_at".freeze

      Day = Struct.new(:date, :locations) do
        def scans_count
          locations.sum { |location| location.scans.size }
        end

        def products_count
          locations.flat_map(&:scans).map(&:product_id).compact.uniq.size
        end
      end

      # Consecutive scans at the same lat/lng (not a database model)
      Location = Struct.new(:scans) do
        def lat
          scans.first.lat
        end

        def lng
          scans.first.lng
        end

        def addresses
          scans.map(&:address).reject(&:blank?).uniq
        end

        def started_at
          ScanDayReport.scanned_at(scans.first)
        end

        def ended_at
          ScanDayReport.scanned_at(scans.last)
        end

        def scan_ids
          scans.map(&:id).sort
        end

        # One row per product. Scans with no product are grouped by barcode.
        def products
          scans.group_by { |scan| scan.product_id || "barcode:#{scan.barcode}" }
               .values
               .map { |group| ProductRow.new(group) }
        end
      end

      ProductRow = Struct.new(:scans) do
        def product
          scans.first.product
        end

        def product_id
          scans.first.product_id
        end

        def barcodes
          scans.map(&:barcode).reject(&:blank?).uniq
        end

        def scan_ids
          scans.map(&:id).sort
        end
      end

      # The actual time of a scan
      def self.scanned_at(scan)
        scan.created_at.in_time_zone
      end

      # The day a scan falls on, in the app's time zone (matches day_sql)
      def self.scan_day(scan)
        scanned_at(scan).to_date
      end

      attr_reader :user_id, :page, :start_date, :end_date, :scan_mode

      def initialize(user_id, page: 1, start_date: nil, end_date: nil, scan_mode: nil)
        @user_id = user_id
        @page = [page.to_i, 1].max
        @start_date = start_date
        @end_date = end_date
        @scan_mode = scan_mode.presence
      end

      # Newest day first
      def days
        @days ||= begin
          scans_by_date = scans_on(dates).group_by { |scan| self.class.scan_day(scan) }
          dates.map { |date| Day.new(date, split_by_location(scans_by_date.fetch(date, []))) }
        end
      end

      def next_page?
        dates_with_extra.size > DAYS_PER_PAGE
      end

      def date_filtered?
        start_date.present? || end_date.present?
      end

      # Scans read for this user in the date range, before the per-day minimum
      def scans_in_range_count
        @scans_in_range_count ||= scans_in_range.reorder(nil).count
      end

      # Days in the range left out for having fewer than MIN_SCANS_PER_DAY scans,
      # newest first, as { date => scans }. Shown on the page so no scans go missing silently.
      def skipped_days
        @skipped_days ||= scans_in_range
          .reorder(nil)
          .group(Arel.sql(day_sql))
          .having("COUNT(*) < ?", MIN_SCANS_PER_DAY)
          .count
          .sort_by { |date, _| date }
          .reverse
          .to_h
      end

      def skipped_scans_count
        skipped_days.values.sum
      end

      # Any scans for this user in the chosen scan mode, ignoring the dates
      def any_scans?
        user_scans.exists?
      end

      # Any scans for this user within the dates
      def any_scans_in_range?
        scans_in_range.exists?
      end

      private

      def user_scans
        scope = Scan.where(user_id: user_id)
        scope = scope.where(scan_mode: scan_mode) if scan_mode
        scope
      end

      # Whole days in the app's time zone. Compares created_at directly so the database
      # can use an index, and so the filter matches the days shown exactly.
      def scans_in_range
        scope = user_scans
        scope = scope.where("scans.created_at >= ?", day_start(start_date)) if start_date
        scope = scope.where("scans.created_at < ?", day_start(end_date + 1)) if end_date
        scope
      end

      def day_start(date)
        Time.zone.local(date.year, date.month, date.day)
      end

      def dates
        dates_with_extra.first(DAYS_PER_PAGE)
      end

      # Fetches one more than a page holds, to know whether there is a next page.
      # reorder, not order, so Scan's default sort is dropped from the grouped query.
      def dates_with_extra
        @dates_with_extra ||= scans_in_range
          .group(Arel.sql(day_sql))
          .having("COUNT(*) >= ?", MIN_SCANS_PER_DAY)
          .reorder(Arel.sql("#{day_sql} DESC"))
          .offset((page - 1) * DAYS_PER_PAGE)
          .limit(DAYS_PER_PAGE + 1)
          .pluck(Arel.sql(day_sql))
      end

      # Loads each product's variants and media too, for the thumbnails
      def scans_on(dates)
        return [] if dates.empty?

        # dates is newest first; fetch the whole span, then keep only the listed days
        user_scans
          .where("scans.created_at >= ? AND scans.created_at < ?", day_start(dates.last), day_start(dates.first + 1))
          .includes(product: { product_variants: :media })
          .reorder(Arel.sql("#{SCANNED_AT}, scans.id"))
          .to_a
          .select { |scan| dates.include?(self.class.scan_day(scan)) }
      end

      # Starts a new location each time lat or lng differs from the previous scan
      def split_by_location(scans)
        scans.slice_when { |a, b| [a.lat, a.lng] != [b.lat, b.lng] }
             .map { |group| Location.new(group) }
      end

      # Times are stored in UTC, so convert before taking the date
      def day_sql
        zone = Scan.connection.quote(Time.zone.tzinfo.name)
        "(#{SCANNED_AT} AT TIME ZONE 'UTC' AT TIME ZONE #{zone})::date"
      end
    end
  end
end