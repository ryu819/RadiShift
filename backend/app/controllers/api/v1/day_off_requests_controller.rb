# frozen_string_literal: true

module Api
  module V1
    class DayOffRequestsController < ApplicationController
      CREATE_ERROR_MESSAGES = {
        past_date: "今日以前の日付には申請できません。",
        inactive_day_off_type: "この休みパターンは現在利用できません。",
        already_assigned: "すでに休みが割り当てられているため申請できません。",
        return_assignment_missing: "返上対象の休み割当が存在しません。",
        return_assignment_not_from_request: "管理者が設定した休み割当は返上できません。",
        slot_not_set: "休み枠が設定されていないため、申請できません。",
        slot_full: "休み枠に空きがないため、申請できません。"
      }.freeze

      APPROVAL_ERROR_MESSAGES = {
        past_date: "今日以前の日付の申請は承認できません。",
        inactive_day_off_type: "この休みパターンは現在利用できないため承認できません。",
        already_assigned: "すでに休みが割り当てられているため承認できません。",
        return_assignment_missing: "返上対象の休み割当が存在しないため承認できません。",
        return_assignment_not_from_request: "管理者が設定した休み割当は返上できないため承認できません。",
        slot_not_set: "休み枠が設定されていないため、承認できません。",
        slot_full: "休み枠に空きがないため、承認できません。"
      }.freeze

      before_action :require_admin!, only: [:update]
      before_action :set_day_off_request_for_update, only: [:update]
      before_action :set_day_off_request_for_destroy, only: [:destroy]
      before_action :validate_schedule_day_for_facility!, only: [:create]
      before_action :validate_day_off_type_for_facility!, only: [:create]

      def index
        schedule_month = current_user.facility.schedule_months.find(
          params[:schedule_month_id]
        )
        day_off_requests = current_user.day_off_requests
                             .where(schedule_day: schedule_month.schedule_days)
                             .includes(:schedule_day, :day_off_type)
                             .order(created_at: :desc)

        render json: day_off_requests.as_json(
          {
            only: [:id, :user_id, :schedule_day_id, :day_off_type_id, :request_status, :is_return, :created_at],
            include: {
              schedule_day: {
                only: [:date],
                methods: [
                  :weekday_label
                ]
              },
              day_off_type: {
                only: [:name, :color_code]
              }
            }
          }
        ), status: :ok
      end

      def create
        day_off_request = build_day_off_request

        unless day_off_request.valid?
          return render json: {
            message: "休み希望の申請に失敗しました。",
            errors: day_off_request.errors.to_hash(true)
          }, status: :unprocessable_content
        end

        error = past_date_error(day_off_request)
        error ||= DayOffRequest.transaction do
          create_day_off_request!(day_off_request)
        end

        if error
          return render json: { message: CREATE_ERROR_MESSAGES[error] },
                        status: :unprocessable_content
        end

        render json: {
          message: day_off_request_message(day_off_request)
        }, status: :created
      end

      def update
        @day_off_request.with_lock do
          unless @day_off_request.pending?
            return render json: {
              message: "この申請はすでに処理されています。"
            }, status: :conflict
          end

          @day_off_request.assign_attributes(day_off_request_update_params)

          if @day_off_request.approved?
            lock_day_off_type!(@day_off_request)

            error = past_date_error(@day_off_request) || day_off_request_error(@day_off_request)
            return render json: { message: APPROVAL_ERROR_MESSAGES[error] }, status: :unprocessable_content if error
          end

          @day_off_request.save!

          apply_day_off_assignment!(@day_off_request) if @day_off_request.approved?

          message =
            if @day_off_request.approved?
              "申請を承認し、シフトを変更しました。"
            else
              "申請を否認しました。"
            end

          render json: {
            message: message
          }, status: :ok
        end
      end

      def destroy
        @day_off_request.with_lock do
          unless @day_off_request.pending?
            return render json: {
              message: "この申請はすでに処理されています。"
            }, status: :conflict
          end

          @day_off_request.destroy!

          render json: {
            message: "休み希望を削除しました。"
          }, status: :ok
        end
      end

      private

      def set_day_off_request_for_update
        @day_off_request = current_user.facility.day_off_requests.find(params[:id])
      end

      def set_day_off_request_for_destroy
        @day_off_request = current_user.day_off_requests.find(params[:id])
      end

      def day_off_request_params
        params.require(:day_off_request).permit(:schedule_day_id, :day_off_type_id, :is_return)
      end

      def day_off_request_update_params
        params.require(:day_off_request).permit(:request_status)
      end

      def validate_schedule_day_for_facility!
        schedule_day_id = day_off_request_params[:schedule_day_id]

        return if schedule_day_id.blank?
        return if ScheduleDay.joins(:schedule_month).exists?(
          id: schedule_day_id,
          schedule_months: {
            facility_id: current_user.facility_id
          }
        )

        render json: { message: "対象日が存在しません。" }, status: :not_found
      end

      def validate_day_off_type_for_facility!
        day_off_type_id = day_off_request_params[:day_off_type_id]

        return if day_off_type_id.blank?
        return if current_user.facility.day_off_types.exists?(id: day_off_type_id)

        render json: { message: "休みパターンが存在しません。" }, status: :not_found
      end

      def build_day_off_request
        day_off_request = current_user.day_off_requests.build(day_off_request_params)
        day_off_request.facility = current_user.facility
        day_off_request.request_status = :pending

        day_off_request
      end

      def lock_day_off_type!(day_off_request)
        return if day_off_request.is_return?

        day_off_request.day_off_type = DayOffType.lock.find(day_off_request.day_off_type_id)
      end

      def create_day_off_request!(day_off_request)
        lock_day_off_type!(day_off_request)

        error = day_off_request_error(day_off_request)
        return error if error

        day_off_request.save!

        if day_off_slot_exists?(day_off_request) && !over_request_deadline?(day_off_request)
          apply_day_off_assignment!(day_off_request)
          day_off_request.approved!
        end

        nil
      end

      def past_date_error(day_off_request)
        :past_date if day_off_request.schedule_day.date <= Date.current
      end

      def day_off_request_error(day_off_request)
        return return_assignment_error(day_off_request) if day_off_request.is_return?
        return :inactive_day_off_type unless day_off_request.day_off_type.is_active?
        return :already_assigned if find_day_off_assignment(day_off_request)

        day_off_slot_error(day_off_request)
      end

      def return_assignment_error(day_off_request)
        day_off_assignment = find_day_off_assignment(day_off_request)
        return :return_assignment_missing unless day_off_assignment

        :return_assignment_not_from_request unless day_off_assignment.created_from_request?
      end

      def day_off_slot_error(day_off_request)
        day_off_slot = find_day_off_slot(day_off_request)

        unless day_off_slot
          return :slot_not_set if day_off_request.day_off_type.uses_slot?

          return
        end

        assigned_count =
          DayOffAssignment.where(
            schedule_day_id: day_off_request.schedule_day_id,
            day_off_type_id: day_off_request.day_off_type_id
          ).count

        :slot_full if assigned_count >= day_off_slot.max_slots
      end

      def find_day_off_slot(day_off_request)
        DayOffSlot
          .lock
          .find_by(
            schedule_day_id: day_off_request.schedule_day_id,
            day_off_type_id: day_off_request.day_off_type_id
          )
      end

      def day_off_slot_exists?(day_off_request)
        DayOffSlot.exists?(
          schedule_day_id: day_off_request.schedule_day_id,
          day_off_type_id: day_off_request.day_off_type_id
        )
      end

      def over_request_deadline?(day_off_request)
        deadline_date = current_user.facility.request_deadline_date_for(
          day_off_request.schedule_day.date
        )

        Date.current > deadline_date
      end

      def find_day_off_assignment(day_off_request)
        DayOffAssignment
          .lock
          .find_by(
            schedule_day_id: day_off_request.schedule_day_id,
            user_id: day_off_request.user_id,
            day_off_type_id: day_off_request.day_off_type_id
          )
      end

      def return_day_off_assignment!(day_off_request)
        day_off_assignment = find_day_off_assignment(day_off_request)
        day_off_assignment.destroy!
      end

      def create_day_off_assignment!(day_off_request)
        DayOffAssignment.create!(
          schedule_day: day_off_request.schedule_day,
          user: day_off_request.user,
          day_off_type: day_off_request.day_off_type,
          day_off_request: day_off_request
        )
      end

      def apply_day_off_assignment!(day_off_request)
        if day_off_request.is_return?
          return_day_off_assignment!(day_off_request)
        else
          create_day_off_assignment!(day_off_request)
        end
      end

      def day_off_request_message(day_off_request)
        return "申請は承認されました。" if day_off_request.approved?
        return "申請は否認されました。" if day_off_request.rejected?

        "承認待ちとして申請されました。"
      end
    end
  end
end
