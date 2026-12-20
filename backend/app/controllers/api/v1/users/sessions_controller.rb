# frozen_string_literal: true

module Api
  module V1
    module Users
      class SessionsController < Devise::SessionsController
        include DeviseHackFakeSession
        wrap_parameters false
        respond_to :json

        LOGIN_ATTEMPTS_LIMIT = 10
        LOGIN_ATTEMPTS_PERIOD = 10.minutes
        EMAIL_MAX_LENGTH = 255
        LOGIN_KEY_SALT = "login-rate-limit"

        before_action :require_login_email!, if: -> { action_name == "create" }
        rate_limit to: LOGIN_ATTEMPTS_LIMIT, within: LOGIN_ATTEMPTS_PERIOD, only: :create,
                   by: :login_rate_limit_key, store: RateLimitCounter, with: :render_login_limit_exceeded

        private

        def require_login_email!
          user = params[:user]
          email = user[:email] if user.is_a?(ActionController::Parameters)
          @login_email = email.strip.downcase if email.is_a?(String)
          return if @login_email.present? && @login_email.length <= EMAIL_MAX_LENGTH

          render json: { error: "メールアドレスを入力してください。" }, status: :bad_request
        end

        def login_rate_limit_key
          email_bind = ActiveRecord::Relation::QueryAttribute.new("email", @login_email, User.type_for_attribute("email"))
          email_collation_key = User.with_connection do |connection|
            connection.select_value("SELECT WEIGHT_STRING(CONVERT(? USING utf8mb4) COLLATE utf8mb4_0900_ai_ci)", "Rate limit", [email_bind])
          end
          raise RateLimitCounter::Unavailable unless email_collation_key

          hmac_secret = Rails.application.key_generator.generate_key(LOGIN_KEY_SALT)
          OpenSSL::HMAC.hexdigest("SHA256", hmac_secret, email_collation_key)
        rescue ActiveRecord::ActiveRecordError
          raise RateLimitCounter::Unavailable
        end

        def render_login_limit_exceeded
          render json: { error: "ログインの試行回数が上限に達しました。しばらくしてから再度お試しください。" }, status: :too_many_requests
        end

        def respond_with(resource, _opts = {})
          render json: { message: "ログインしました。" }, status: :ok
        end

        def respond_to_on_destroy(resource)
          current_user ? log_out_success : log_out_failure
        end

        def log_out_success
          render json: { message: "ログアウトしました。" }, status: :ok
        end

        def log_out_failure
          render json: { message: "ログアウトに失敗しました。" }, status: :unauthorized
        end
      end
    end
  end
end
