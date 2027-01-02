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
    # Each page holds SCANS_PER_PAGE scans, because product details and images are loaded for
    # every scan shown. A busy day can therefore run over several pages.
    #
    # Everything (the day a scan falls on, the date filter, the times and the order) uses
    # created_at, the actual time the scan was saved. scan_date is not used: it holds only a
    # date (midnight), and mixing the two columns made days and times disagree.
    class ScanDayReport
      MIN_SCANS_PER_DAY = 5
      SCANS_PER_PAGE = 15

      SCANNED_AT = "scans.created_at".freeze

      # One day's scans on the current page. offset is how many of the day's scans are on
      # earlier pages; total_scans is the whole day's count, whatever page they are on.
      Day = Struct.new(:date, :locations, :offset, :total_scans) do
        def split?
          scans_count < total_scans
        end

        def first_position
          offset + 1
        end

        def last_position
          offset + scans_count
        end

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

      attr_reader :user_id, :start_date, :end_date, :scan_mode

      def initialize(user_id, page: 1, start_date: nil, end_date: nil, scan_mode: nil)
        @user_id = user_id
        @requested_page = [page.to_i, 1].max
        @start_date = start_date
        @end_date = end_date
        @scan_mode = scan_mode.presence
      end

      # The days on this page, newest first, with each day's scans oldest first
      def days
        @days ||= begin
          slices = day_slices
          ids = slices.map { |slice| scan_ids_for(slice) }
          scans = scans_with_products(ids.flatten)

          slices.zip(ids).map do |slice, day_ids|
            Day.new(slice[:date], split_by_location(scans.values_at(*day_ids).compact), slice[:offset], slice[:total])
          end
        end
      end

      # The current page number. A number past the end gives the last page.
      def page
        [@requested_page, total_pages].min
      end

      def total_pages
        [(shown_scans_count / SCANS_PER_PAGE.to_f).ceil, 1].max
      end

      # Scans on all pages together, after the per-day minimum
      def shown_scans_count
        shown_day_counts.values.sum
      end

      # For the will_paginate view helper
      def pagination
        WillPaginate::Collection.new(page, SCANS_PER_PAGE, shown_scans_count)
      end

      def date_filtered?
        start_date.present? || end_date.present?
      end

      # Scans read for this user in the date range, before the per-day minimum
      def scans_in_range_count
        day_counts.values.sum
      end

      # Days in the range left out for having fewer than MIN_SCANS_PER_DAY scans,
      # newest first, as { date => scans }. Shown on the page so no scans go missing silently.
      def skipped_days
        @skipped_days ||= day_counts.select { |_, count| count < MIN_SCANS_PER_DAY }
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
        day_counts.any?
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
        scope = user_scans.where.not(created_at: nil)
        scope = scope.where("scans.created_at >= ?", day_start(start_date)) if start_date
        scope = scope.where("scans.created_at < ?", day_start(end_date + 1)) if end_date
        scope
      end

      def day_start(date)
        Time.zone.local(date.year, date.month, date.day)
      end

      def shown_day_counts
        @shown_day_counts ||= day_counts.reject { |_, count| count < MIN_SCANS_PER_DAY }
      end

      # Which part of which days falls on this page
      def day_slices
        page_start = (page - 1) * SCANS_PER_PAGE
        page_end = page_start + SCANS_PER_PAGE
        day_start_position = 0

        shown_day_counts.filter_map do |date, total|
          from = [page_start - day_start_position, 0].max
          to = [page_end - day_start_position, total].min
          day_start_position += total
          { date: date, offset: from, limit: to - from, total: total } if from < to
        end
      end

      # Scans per day in the range, newest day first, as { date => scans }. One query that the
      # page numbers, the skipped days and the totals all share.
      # reorder(nil) drops Scan's default sort from the grouped query.
      def day_counts
        @day_counts ||= scans_in_range
          .reorder(nil)
          .group(Arel.sql(day_sql))
          .count
          .sort_by { |date, _| date }
          .reverse
          .to_h
      end

      def scan_ids_for(slice)
        user_scans
          .where("scans.created_at >= ? AND scans.created_at < ?", day_start(slice[:date]), day_start(slice[:date] + 1))
          .reorder(Arel.sql("#{SCANNED_AT}, scans.id"))
          .offset(slice[:offset])
          .limit(slice[:limit])
          .pluck(:id)
      end

      # { id => scan }. Loads products, variants and media (for the thumbnails) together,
      # and only for the scans on this page.
      def scans_with_products(ids)
        return {} if ids.empty?

        Scan.where(id: ids).reorder(nil).includes(product: { product_variants: :media }).index_by(&:id)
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