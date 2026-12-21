# Decides who may use the barcode ninja endpoints.
class Policies::BarcodeNinjaAccessPolicy
  ALLOWED_ROLES = %i[barcode_ninja barcode_ninja_manager admin].freeze

  def self.denial_message
    "You must be a barcode ninja, a barcode ninja manager or an admin"
  end

  def initialize(user)
    @user = user
  end

  def allowed?
    return false unless @user

    ALLOWED_ROLES.any? { |role| @user.public_send(:"#{role}?") }
  end
end