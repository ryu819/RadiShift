# frozen_string_literal: true

require "rails_helper"
require "open3"

RSpec.describe "ログイン・デモの回数制限の競合", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include_context "回数制限をテストごとに分ける"
  self.use_transactional_tests = false

  let(:counter_key) { "spec:#{SecureRandom.hex}" }
  let(:email) { "#{SecureRandom.hex}@example.com" }
  let(:login_limit) { 10 }
  let(:demo_limit) { 20 }
  let(:demo_period) { 1.hour }
  let(:counter_period) { 10.minutes }
  let(:sync_timeout) { 5.seconds }
  let(:demo_counter_key) { "rate-limit:api/v1/demo_sessions:all" }

  def run_simultaneously
    barrier = Concurrent::CyclicBarrier.new(2)
    threads = Array.new(2) do |index|
      Thread.new do
        ApplicationRecord.with_connection do
          raise "同期できませんでした" unless barrier.wait(sync_timeout)

          yield index
        end
      end
    end
    threads.map(&:value)
  ensure
    threads&.each(&:join)
  end

  def increment
    RateLimitCounter.increment(counter_key, 1, expires_in: counter_period)
  end

  def use_half_of_limits_in_another_process
    output, error, status = Open3.capture3(
      {
        "RAILS_ENV" => "test", "SPEC_NAMESPACE" => counter_prefix, "SPEC_EMAIL" => email,
        "SPEC_LOGIN_ATTEMPTS" => (login_limit / 2).to_s, "SPEC_DEMO_STARTS" => (demo_limit / 2).to_s
      },
      RbConfig.ruby, Rails.root.join("bin/rails").to_s, "runner", "-", stdin_data: <<~RUBY
        abort unless Rails.env.test?
        require "active_support/testing/time_helpers"
        extend ActiveSupport::Testing::TimeHelpers
        travel_to Time.at(#{Time.current.to_i})
        prefix = ENV.fetch("SPEC_NAMESPACE")
        increment = RateLimitCounter.method(:increment)
        RateLimitCounter.define_singleton_method(:increment) do |key, amount, expires_in:|
          where("counter_key LIKE ?", prefix + "%").scoping { increment.call(prefix + key, amount, expires_in:) }
        end
        session = ActionDispatch::Integration::Session.new(Rails.application)
        user = { email: ENV.fetch("SPEC_EMAIL"), password: "incorrect" }
        Api::V1::DemoSessionsController.define_method(:create) { head :created }
        logins = Array.new(Integer(ENV.fetch("SPEC_LOGIN_ATTEMPTS"))) { session.post("/api/v1/login", params: { user: user }, as: :json) }
        demos = Array.new(Integer(ENV.fetch("SPEC_DEMO_STARTS"))) { session.post("/api/v1/demo_session") }
        puts [logins, demos].to_json
      RUBY
    )
    raise error unless status.success?

    JSON.parse(output.lines.last)
  end

  def login_and_demo_statuses
    login = post user_session_path, params: { user: { email:, password: "incorrect" } }, as: :json
    demo = post api_v1_demo_session_path
    [login, demo]
  end

  it "終了した2つのRailsプロセスの試行を合算し、期限後に再開する" do
    freeze_time
    2.times do
      expect(use_half_of_limits_in_another_process).to eq([Array.new(login_limit / 2, 401), Array.new(demo_limit / 2, 201)])
    end
    ApplicationRecord.transaction do
      expect(login_and_demo_statuses).to eq([429, 429])
      travel demo_period
      expect(login_and_demo_statuses).to eq([401, 201])
      raise ActiveRecord::Rollback
    end
  end

  it "初回と期限直後の同時加算をどちらも失わない" do
    freeze_time
    expect(run_simultaneously { increment }).to contain_exactly(1, 2)
    travel counter_period
    expect(run_simultaneously { increment }).to contain_exactly(1, 2)
  end

  it "別メールのログインの初回加算が重なっても両方1回ずつ数える" do
    results = run_simultaneously do |index|
      session = ActionDispatch::Integration::Session.new(Rails.application)
      session.post(user_session_path, params: { user: { email: "#{index}#{email}", password: "incorrect" } }, as: :json)
    end
    expect(results).to eq([401, 401])
    expect(spec_counters.pluck(:hits)).to eq([1, 1])
  end

  def expired_counter
    increment
    travel counter_period + 1.minute
    RateLimitCounter.find("#{counter_prefix}#{counter_key}")
  end

  it "古い行の再利用と別キーの掃除が重なっても新しいカウンタを失わない" do
    cleanup_thread = nil
    results = expired_counter.with_lock do
      cleanup_thread = Thread.new { RateLimitCounter.increment(SecureRandom.hex, 1, expires_in: counter_period) }
      expect(cleanup_thread.join(sync_timeout)).to be_present
      [cleanup_thread.value, increment]
    end
    expect(results).to eq([1, 1])
    expect(increment).to eq(2)
  ensure
    cleanup_thread&.join
  end

  it "残り1回のログインで片方だけが認証処理に進む" do
    payload = { user: { email:, password: "incorrect" } }
    (login_limit - 1).times { post user_session_path, params: payload, as: :json }
    results = run_simultaneously do
      session = ActionDispatch::Integration::Session.new(Rails.application)
      session.post(user_session_path, params: payload, as: :json)
    end
    expect(results).to contain_exactly(401, 429)
  end

  context "デモを作成するとき" do
    let(:created_demo_environments) { Queue.new }

    before do
      allow(DemoDataBuilder).to receive(:call).and_wrap_original do |original, demo_environment:|
        created_demo_environments << demo_environment
        original.call(demo_environment:)
      end
    end

    after { created_demo_environments.pop.destroy! until created_demo_environments.empty? }

    it "ログインとデモ開始の初回加算が重なっても両方1回ずつ数える" do
      results = run_simultaneously do |index|
        session = ActionDispatch::Integration::Session.new(Rails.application)
        next session.post(api_v1_demo_session_path) if index.zero?

        session.post(user_session_path, params: { user: { email:, password: "incorrect" } }, as: :json)
      end
      expect(results).to contain_exactly(401, 201)
      expect(spec_counters.pluck(:hits)).to eq([1, 1])
    end

    it "残り1回のデモで生成するのは1件だけ" do
      (demo_limit - 1).times { RateLimitCounter.increment(demo_counter_key, 1, expires_in: demo_period) }
      results = run_simultaneously { ActionDispatch::Integration::Session.new(Rails.application).post(api_v1_demo_session_path) }
      expect(results).to contain_exactly(201, 429)
      expect(created_demo_environments.size).to eq(1)
    end
  end
end
