module ScanReportsHelper
  def scan_report_user_label(user, user_id)
    name = user && (user.try(:name).presence || user.try(:email).presence)
    name ? "#{name} (user #{user_id})" : "User #{user_id}"
  end

  # Links to the product page, the same way the products index does (link_to product)
  def scan_report_product(row)
    product = row.product
    if product
      name = product.name.presence || "Product #{product.id}"
      link_to name, product
    elsif row.product_id
      "Product #{row.product_id} (deleted)"
    else
      "No product matched"
    end
  end

  # First image across the product's variants, as on the products index.
  # Media live on product_variants, not on the product itself.
  def scan_report_product_image(product)
    media = product&.product_variants&.flat_map(&:media)&.find { |m| m.image? && m.file.present? }
    return content_tag(:span, "No image", class: "no-image") unless media

    image = image_tag(media.file.thumb.url, alt: product.name.to_s, class: "thumb", loading: "lazy")
    link_to image, product, tabindex: -1, "aria-hidden": true
  end

  # Describes the date range in words, for the heading
  def scan_report_range_label(report)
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

  def scan_report_time_range(location)
    [location.started_at, location.ended_at].map { |time| time.strftime("%Y-%m-%d %H:%M:%S %Z") }.uniq.join(" to ")
  end

  def scan_report_id_range(location)
    [location.scan_ids.first, location.scan_ids.last].uniq.join(" to ")
  end

  # Keeps the user and dates when moving between pages
  def scan_report_page_path(page)
    # url_for with only params reuses the current controller and action, whatever the route is named
    url_for(user_id: @user_id, start_date: @start_date_text.presence,
            end_date: @end_date_text.presence, page: page, only_path: true)
  end
end



