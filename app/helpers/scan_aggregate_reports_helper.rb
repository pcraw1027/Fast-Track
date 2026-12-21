module ScanAggregateReportsHelper
  def aggregate_user_label(users, user_id)
    user = users[user_id]
    name = user && (user.try(:name).presence || user.try(:email).presence)
    name ? "User #{user_id}: #{name}" : "User #{user_id}"
  end

  def aggregate_time(time)
    time.strftime("%Y-%m-%d %H:%M:%S %Z")
  end

  def aggregate_range_label(report)
    format = ->(date) { date.strftime("%-d %b %Y") }
    if report.start_date && report.end_date
      "#{format.(report.start_date)} to #{format.(report.end_date)}"
    elsif report.start_date
      "From #{format.(report.start_date)}"
    elsif report.end_date
      "Up to #{format.(report.end_date)}"
    else
      "All dates"
    end
  end
end