# Reads the optional start_date and end_date params and checks them.
# Both can be blank. Adds messages to @errors when a rule is broken.
module ScanReportDateRange
  extend ActiveSupport::Concern

  private

  def parse_date_range
    @start_date_text = params[:start_date].to_s.strip
    @end_date_text = params[:end_date].to_s.strip
    today = Time.zone.today
    start_date = parse_report_date(@start_date_text, "Start date")
    end_date = parse_report_date(@end_date_text, "End date")

    if end_date && end_date > today
      @errors << "End date must be today (#{today.strftime('%-d %b %Y')}) or earlier."
    end
    if start_date && start_date > today
      @errors << "Start date must be today (#{today.strftime('%-d %b %Y')}) or earlier."
    end
    if start_date && end_date && start_date > end_date
      @errors << "Start date must be on or before the end date."
    end

    [start_date, end_date]
  end

  def parse_report_date(text, name)
    return nil if text.empty?

    Date.iso8601(text)
  rescue ArgumentError
    @errors << "#{name} is not a valid date. Use the date picker, or the format YYYY-MM-DD."
    nil
  end
end
