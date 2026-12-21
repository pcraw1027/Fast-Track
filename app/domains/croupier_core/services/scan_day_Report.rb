module Domains
  module CroupierCore
    # One user's scans, split by day and then by location within each day.
    #
    #   report = ScanDayReport.new(25, start_date: Date.new(2026, 12, 1), end_date: Date.current)
    #   report.days.each { |day| day.date; day.locations.each(&:products) }
    #
    # Days follow the app's time zone (config.time_zone). Days with fewer than
    # MIN_SCANS_PER_DAY scans in total are left out. Leave either date nil for no limit on that side.
    class ScanDayReport
      MIN_SCANS_PER_DAY = 5
      DAYS_PER_PAGE = 10

      # The date a scan belongs to. scan_date can be empty, so fall back to created_at.
      SCAN_DAY_SOURCE = "COALESCE(scans.scan_date, scans.created_at)".freeze

      # The actual time of a scan. scan_date is saved as a date only (midnight),
      # so the real time of day comes from created_at.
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

      # The date a scan belongs to, matching day_sql
      def self.scan_day(scan)
        (scan.scan_date || scan.created_at).in_time_zone.to_date
      end

      attr_reader :user_id, :page, :start_date, :end_date

      def initialize(user_id, page: 1, start_date: nil, end_date: nil)
        @user_id = user_id
        @page = [page.to_i, 1].max
        @start_date = start_date
        @end_date = end_date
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

      # Any scans at all for this user, ignoring the dates
      def any_scans?
        user_scans.exists?
      end

      # Any scans for this user within the dates
      def any_scans_in_range?
        scans_in_range.exists?
      end

      private

      def user_scans
        Scan.where(user_id: user_id)
      end

      # Filters on whole days in the app's time zone, matching how scans are grouped
      def scans_in_range
        scope = user_scans
        scope = scope.where("#{day_sql} >= ?", start_date) if start_date
        scope = scope.where("#{day_sql} <= ?", end_date) if end_date
        scope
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

        user_scans
          .where("#{day_sql} IN (?)", dates)
          .includes(product: { product_variants: :media })
          .reorder(Arel.sql("#{SCANNED_AT}, scans.id"))
          .to_a
      end

      # Starts a new location each time lat or lng differs from the previous scan
      def split_by_location(scans)
        scans.slice_when { |a, b| [a.lat, a.lng] != [b.lat, b.lng] }
             .map { |group| Location.new(group) }
      end

      # Times are stored in UTC, so convert before taking the date
      def day_sql
        zone = Scan.connection.quote(Time.zone.tzinfo.name)
        "(#{SCAN_DAY_SOURCE} AT TIME ZONE 'UTC' AT TIME ZONE #{zone})::date"
      end
    end
  end
end