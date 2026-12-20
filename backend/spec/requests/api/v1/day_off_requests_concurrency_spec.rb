# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::DayOffRequests 残り1枠への同時の承認", type: :request do
  include_context "回数制限をテストごとに分ける"
  self.use_transactional_tests = false

  let(:facility) { create(:facility) }
  let(:schedule_day_date) { Date.current.next_month(2) }
  let(:schedule_month) { create(:schedule_month, facility: facility, year: schedule_day_date.year, month: schedule_day_date.month) }
  let(:schedule_day) { create(:schedule_day, schedule_month: schedule_month, date: schedule_day_date) }
  let(:day_off_type) { create(:day_off_type, facility: facility, uses_slot: true) }
  let(:admin) { create(:user, facility: facility, is_admin: true) }
  let(:first_user) { create(:user, facility: facility) }
  let(:second_user) { create(:user, facility: facility) }
  let(:assignment_count) { DayOffAssignment.where(schedule_day: schedule_day, day_off_type: day_off_type).count }

  before { create(:day_off_slot, schedule_day: schedule_day, day_off_type: day_off_type, max_slots: 1) }

  after { delete_created_records unless @request_thread&.alive? }

  context "ほかの処理が最後の1枠を確定させる途中に、自動承認の申請が来た時" do
    it "満枠で422になり、休み割当は1件のままで、申請は作られない" do
      result = send_while_last_slot_is_being_taken(day_off_request_by(second_user))

      expect(result).to eq(status: 422, message: "休み枠に空きがないため、申請できません。")
      expect(assignment_count).to eq(1)
      expect(DayOffRequest.where(user: second_user)).to be_empty
    end
  end

  context "ほかの処理が最後の1枠を確定させる途中に、管理者承認が来た時" do
    let!(:pending_request) do
      create(:day_off_request, facility: facility, user: second_user, schedule_day: schedule_day, day_off_type: day_off_type)
    end

    it "満枠で422になり、休み割当は1件のままで、申請は承認待ちのまま残る" do
      result = send_while_last_slot_is_being_taken(approval_of(pending_request))

      expect(result).to eq(status: 422, message: "休み枠に空きがないため、承認できません。")
      expect(assignment_count).to eq(1)
      expect(pending_request.reload).to be_pending
    end
  end

  def day_off_request_by(user)
    {
      method: :post,
      path: api_v1_day_off_requests_path,
      params: { day_off_request: { schedule_day_id: schedule_day.id, day_off_type_id: day_off_type.id, is_return: false } },
      headers: { "Authorization" => login_and_get_token(user) }
    }
  end

  def approval_of(day_off_request)
    {
      method: :put,
      path: api_v1_day_off_request_path(day_off_request),
      params: { day_off_request: { request_status: "approved" } },
      headers: { "Authorization" => login_and_get_token(admin) }
    }
  end

  def send_while_last_slot_is_being_taken(request)
    begin
      DayOffType.transaction do
        DayOffType.lock.find(day_off_type.id)
        create(:day_off_assignment, schedule_day: schedule_day, day_off_type: day_off_type, user: first_user)
        @request_thread = Thread.new { send_request(request) }
        wait_until_day_off_type_lock_is_waited
      end
    ensure
      @request_thread&.join(innodb_lock_wait_timeout + 10)
    end
    raise "後の処理が、時間内に終わらなかった" if @request_thread.alive?

    @request_thread.value
  end

  def send_request(request)
    session = ActionDispatch::Integration::Session.new(Rails.application)
    session.process(request[:method], request[:path], params: request[:params], headers: request[:headers])
    { status: session.response.status, message: JSON.parse(session.response.body)["message"] }
  end

  def wait_until_day_off_type_lock_is_waited
    100.times do
      return if day_off_type_lock_waited?

      sleep 0.1
    end
    raise "後の処理が、休み種別の行ロックを待たなかった"
  end

  def day_off_type_lock_waited?
    data_lock = Class.new(ApplicationRecord) { self.table_name = "performance_schema.data_locks" }
    data_lock.exists?(
      OBJECT_SCHEMA: DayOffType.connection_db_config.database,
      OBJECT_NAME: "day_off_types",
      LOCK_STATUS: "WAITING",
      LOCK_DATA: day_off_type.id.to_s
    )
  end

  def innodb_lock_wait_timeout
    ActiveRecord::Base.with_connection { |connection| connection.select_value("SELECT @@innodb_lock_wait_timeout") }.to_i
  end

  def delete_created_records
    schedule_day_ids = ScheduleDay.where(schedule_month: ScheduleMonth.where(facility: facility)).ids
    DayOffAssignment.where(schedule_day_id: schedule_day_ids).delete_all
    DayOffRequest.where(facility: facility).delete_all
    DayOffSlot.where(schedule_day_id: schedule_day_ids).delete_all
    DayOffType.where(facility: facility).delete_all
    ScheduleDay.where(id: schedule_day_ids).delete_all
    ScheduleMonth.where(facility: facility).delete_all
    User.where(facility: facility).delete_all
    facility.delete
  end
end
