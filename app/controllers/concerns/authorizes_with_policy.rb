# Lets a controller declare which policy guards its actions:
#   authorize_with Policies::BarcodeNinjaAccessPolicy, only: %i[create update]
module AuthorizesWithPolicy
  extend ActiveSupport::Concern

  class_methods do
    def authorize_with(policy_class, **options)
      before_action(**options) { authorize_request!(policy_class) }
    end
  end

  private

  def authorize_request!(policy_class)
    return if policy_class.new(current_user).allowed?

    render json: { error: policy_class.denial_message }, status: :forbidden
  end
end