class Domains::CroupierCore::ScansController < ApplicationController
  include ScanReportDateRange

  helper_method :scan_mode_options, :scan_mode_label

  before_action :set_scan, only: %i[ edit update destroy ]
  before_action :authenticate_user!, only: %i[ new edit update create destroy ]

  # GET /scans or /scans.json
  def index
    @scans = Domains::CroupierCore::Scan.includes(:user)
                                        .all.paginate(page: params[:page], per_page: 15).order(created_at: :desc, id: :desc)
  end

  # GET /scans/1 or /scans/1.json
  def show
    @scan = Domains::CroupierCore::Scan.includes(:user, :product).find(params[:id])
  end

  # GET /scans/new
  def new
    @scan = Domains::CroupierCore::Scan.new
  end

  # GET /scans/1/edit
  def edit
  end

  # POST /scans or /scans.json
  def create
    finder_claims = Domains::CroupierCore::Operations::ProductFinder.call!(barcode: scan_params[:barcode])
    if finder_claims.payload
      @scan = Domains::CroupierCore::Scan.create(user_id: current_user.id, product_id: finder_claims.payload.id, 
      scan_date: Time.zone.today, barcode: scan_params[:barcode], product_exists: true,
      scan_mode: scan_params[:scan_mode].to_i == 1 ? 1 : 0,
      lat: scan_params[:lat], lng: scan_params[:lng], address: scan_params[:address])
      Domains::CroupierCore::Operations::IncrPitCitProdCount.call!(barcode: scan_params[:barcode])
    else

      @scan = Domains::CroupierCore::Scan.create(user_id: current_user.id, 
      scan_date: Time.zone.today, barcode: scan_params[:barcode], product_exists: false,
      scan_mode: scan_params[:scan_mode].to_i == 1 ? 1 : 0, lat: scan_params[:lat], lng: scan_params[:lng], 
      address: scan_params[:address])
        
      if @scan.id
            @brc_intrf_claims = Domains::CroupierCore::Operations::BarcodeInterface
                                .call!(barcode: scan_params[:barcode], 
              source: "Scan", asin: scan_params[:asin], user_id: current_user.id)
            if scan_params[:uploads].present?
              Domains::CroupierCore::Operations::UploadTrigger.call!(
                  barcode: scan_params[:barcode], 
                  scan_id: @scan.id, 
                  user_id: current_user.id, 
                  asin: scan_params[:asin],
                  brand: upload_record_params[:brand],
                  upload_params: scan_params[:uploads].except(:brand))
            end 
      end
      
    end
    respond_to do |format|
      if finder_claims.payload
        format.html { redirect_to finder_claims.payload, notice: "Scan was successfully created." }
        format.json { render :show, status: :created, location: @scan }
      elsif @brc_intrf_claims&.success?
        format.html { redirect_to @scan, notice:  "Scan was successfully created." }
        format.json { render :show, status: :created, location: @scan }
      else
        format.html { render :new, status: :unprocessable_entity }
        format.json { render json: @scan.errors, status: :unprocessable_entity }
      end
    end
  end

  # PATCH/PUT /scans/1 or /scans/1.json
  def update
    respond_to do |format|
      if @scan.update(scan_params)
        format.html { redirect_to @scan, notice: "Scan was successfully updated." }
        format.json { render :show, status: :ok, location: @scan }
      else
        format.html { render :edit, status: :unprocessable_entity }
        format.json { render json: @scan.errors, status: :unprocessable_entity }
      end
    end
  end

  # DELETE /scans/1 or /scans/1.json
  def destroy
    @scan.destroy

    respond_to do |format|
      format.html { redirect_to domains_croupier_core_scans_path, status: :see_other, notice: "Scan was successfully destroyed." }
      format.json { head :no_content }
    end
  end

  def scan_aggregate_report
    @user_ids_text = params[:user_ids].to_s.strip
    @start_date_text = params[:start_date].to_s.strip
    @end_date_text = params[:end_date].to_s.strip
    @scan_mode = params[:scan_mode].to_s.strip.presence
    @errors = []
    return if @user_ids_text.empty? && @start_date_text.empty? && @end_date_text.empty?

    start_date, end_date = parse_date_range
    user_ids = parse_user_ids
    validate_scan_mode
    return if @errors.any?

    @users = find_users(user_ids)
    @report = Domains::CroupierCore::ScanAggregateReport.new(
      user_ids,
      page: params[:page].to_s.first(6),
      start_date: start_date,
      end_date: end_date,
      scan_mode: @scan_mode
    )
  end

  def user_scan_report
      @user_id = params[:user_id].to_s.strip
      @start_date_text = params[:start_date].to_s.strip
      @end_date_text = params[:end_date].to_s.strip
      @scan_mode = params[:scan_mode].to_s.strip.presence
      @errors = []
      return if @user_id.empty?

      @errors << "Enter a user ID as a whole number, for example 25." unless @user_id.match?(/\A\d{1,18}\z/)
      start_date, end_date = parse_date_range
      validate_scan_mode
      return if @errors.any?

      @user = find_user(@user_id)
      @report = Domains::CroupierCore::ScanDayReport.new(
        @user_id.to_i,
        page: params[:page].to_s.first(6),
        start_date: start_date,
        end_date: end_date,
        scan_mode: @scan_mode
      )
    end

    private

    # Choices for the scan mode filter: [["User", "user"], ...]. Read from the enum on Scan,
    # so a value added there shows up in both reports.
    def scan_mode_options
      Domains::CroupierCore::Scan.scan_modes.keys.map { |mode| [scan_mode_label(mode), mode] }
    end

    def scan_mode_label(mode)
      mode ? mode.humanize : "All scans"
    end

    # Blank means all scans. Adds to @errors when the value is not in the enum.
    def validate_scan_mode
      return if @scan_mode.nil? || Domains::CroupierCore::Scan.scan_modes.key?(@scan_mode)

      @errors << "Choose a scan mode from the list."
    end

    # Both dates are optional. Adds to @errors when a rule is broken.
    def parse_date_range
      today = Time.zone.today
      start_date = parse_date(@start_date_text, "Start date")
      end_date = parse_date(@end_date_text, "End date")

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

    def parse_date(text, name)
      return nil if text.empty?

      Date.iso8601(text)
    rescue ArgumentError
      @errors << "#{name} is not a valid date. Use the date picker, or the format YYYY-MM-DD."
      nil
    end

    # Change User to your user model if it lives in a namespace.
    def find_user(id)
      Domains::Users::User.find_by(id: id)
    end

     # "2" or "2, 25, 50". Keeps the order entered and drops repeats.
    def parse_user_ids
      parts = @user_ids_text.split(",").map(&:strip).reject(&:empty?)
      if parts.empty?
        @errors << "Enter at least one user ID, for example 2 or 2, 25, 50."
        return []
      end

      invalid = parts.reject { |part| part.match?(/\A\d{1,18}\z/) }
      if invalid.any?
        @errors << "These are not valid user IDs: #{invalid.first(5).join(', ')}. Use whole numbers separated by commas."
      end

      ids = parts.grep(/\A\d{1,18}\z/).map(&:to_i).uniq
      limit = Domains::CroupierCore::ScanAggregateReport::MAX_USERS
      @errors << "Enter #{limit} user IDs or fewer at a time." if ids.size > limit
      ids
    end

    # Change User to your user model if it lives in a namespace.
    def find_users(ids)
      Domains::Users::User.where(id: ids).index_by(&:id)
    end



    # Use callbacks to share common setup or constraints between actions.
    def set_scan
      @scan = Domains::CroupierCore::Scan.find(params[:id])
    end

    # Only allow a list of trusted parameters through.
    def scan_params
      params.require(:domains_croupier_core_scan).permit(:barcode, :asin,
      :lat, :lng, :address, :scan_mode, 
       upload: [:product_name, :company_name, :brand, :remarks, 
       { media_attributes: [:id, :file, :media_type, :position, :_destroy] }])
    end
end