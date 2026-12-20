# frozen_string_literal: true

module Api
  module V1
    class DemoSessionsController < ApplicationController
      include DeviseHackFakeSession

      DEMO_STARTS_LIMIT = 20
      DEMO_STARTS_PERIOD = 1.hour

      rate_limit to: DEMO_STARTS_LIMIT, within: DEMO_STARTS_PERIOD, only: :create, by: -> { "all" }, store: RateLimitCounter

      skip_before_action :authenticate_user!
      skip_before_action :reject_deleted_user!
      skip_before_action :require_facility!

      def create
        admin_user = DemoEnvironment.transaction do
          demo_environment = DemoEnvironment.create!

          result = DemoDataBuilder.call(
            demo_environment: demo_environment
          )

          result[:admin_user]
        end

        sign_in(:user, admin_user, store: false)

        render json: {
          message: "デモを開始しました。"
        }, status: :created
      end
    end
  end
end
