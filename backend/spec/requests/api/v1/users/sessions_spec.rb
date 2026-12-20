# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Users::Sessions", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:login_limit) { 10 }
  let(:login_period) { 10.minutes }
  let(:email_max_length) { 255 }
  let(:user) { create(:user) }
  let(:limit_message) { "ログインの試行回数が上限に達しました。しばらくしてから再度お試しください。" }

  def login(email, password = "incorrect", ip: "203.0.113.1")
    post user_session_path, params: { user: { email:, password: } }, env: { "REMOTE_ADDR" => ip }, as: :json
  end

  it "失敗と成功を合算し、正しいパスワードでも11回目にJWTを発行しない" do
    (login_limit - 1).times { login(user.email) }
    login(user.email, user.password)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Authorization"]).to be_present

    2.times do
      login(user.email, user.password)
      expect(response).to have_http_status(:too_many_requests)
      expect(response.parsed_body).to eq("error" => limit_message)
      expect(response.headers["Authorization"]).to be_nil
    end
  end

  it "前後の空白・大文字小文字・IPの違いを無視し、別施設の同じIPの職員は制限しない" do
    admin = create(:user, :admin)
    colleague = create(:user, :with_facility)
    login_limit.times { login("  #{admin.email.upcase} ") }
    login(admin.email, admin.password, ip: "203.0.113.2")
    expect(response).to have_http_status(:too_many_requests)
    expect(RateLimitCounter.pluck(:counter_key).join.downcase).not_to include(admin.email)

    login(colleague.email, colleague.password)
    expect(response).to have_http_status(:ok)
  end

  it "認証DBが同じ利用者と判定する表記は合算する" do
    account = create(:user, email: "test@example.com")
    variants = [account.email, "tést@example.com"]
    expect(User.find_for_database_authentication(email: variants.last)).to eq(account)
    variants.each do |email|
      login(email, account.password)
      expect(response).to have_http_status(:ok)
    end
    (login_limit - variants.size).times { login(account.email) }
    login(variants.last, account.password)
    expect(response).to have_http_status(:too_many_requests)
    expect(response.parsed_body).to eq("error" => limit_message)
    expect(response.headers["Authorization"]).to be_nil
  end

  it "未登録でも同じ回数で同じエラーを返す" do
    email = "unknown@example.com"
    (login_limit / 2).times do
      login(email)
      login("unknówn@example.com")
    end
    expect(response).to have_http_status(:unauthorized)
    login(email)
    expect(response).to have_http_status(:too_many_requests)
    expect(response.parsed_body).to eq("error" => limit_message)
    expect(response.headers["Authorization"]).to be_nil
  end

  it "認証前に拒否したときのログにメールアドレスや照合値を残さない" do
    buffer = StringIO.new
    logger = ActiveSupport::Logger.new(buffer)
    weight = User.connection.select_value("SELECT WEIGHT_STRING(_utf8mb4'test@example.com' COLLATE utf8mb4_0900_ai_ci)")
    login_limit.times { login("test@example.com") }
    Rails.logger.broadcast_to(logger)
    login("test@example.com")
    expect(response).to have_http_status(:too_many_requests)
    expect(buffer.string.match?(/WEIGHT_STRING.*\[FILTERED\]/)).to be(true)
    expect(buffer.string.include?("test@example.com")).to be(false)
    expect(buffer.string.b.include?(weight)).to be(false)
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  it "照合値を取得できなければ加算も認証もしない" do
    allow(User.connection).to receive(:select_value).and_call_original
    allow(User.connection).to receive(:select_value).with(/WEIGHT_STRING/, anything, anything).and_raise(ActiveRecord::StatementInvalid)
    expect { login(user.email, user.password) }.not_to change { RateLimitCounter.count }
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Authorization"]).to be_nil
  end

  it "拒否されても初回から10分で再開する" do
    freeze_time
    started_at = Time.current
    login(user.email)
    travel login_period / 2
    (login_limit - 1).times { login(user.email) }
    expect(response).to have_http_status(:unauthorized)
    travel_to started_at + login_period - 1.second
    login(user.email, user.password)
    expect(response).to have_http_status(:too_many_requests)
    travel 1.second
    login(user.email, user.password)
    expect(response).to have_http_status(:ok)
  end

  it "メールの欠落・空白・配列・オブジェクトは加算せずに拒否する" do
    expect do
      [nil, "  ", ["example"], { address: "example" }].each do |invalid|
        login(invalid)
        expect(response).to have_http_status(:bad_request)
      end
    end.not_to change { RateLimitCounter.count }
  end

  it "前後の空白を除いて255文字まで受け付け、超過時は照合も加算もしない" do
    email = "a@example.com".rjust(email_max_length, "a")
    login(" #{email} ")
    expect(response).to have_http_status(:unauthorized)

    allow(User.connection).to receive(:select_value).and_call_original
    expect { login("a#{email}") }.not_to change { RateLimitCounter.count }
    expect(response).to have_http_status(:bad_request)
    expect(User.connection).not_to have_received(:select_value).with(/WEIGHT_STRING/, anything, anything)
    expect(response.headers["Authorization"]).to be_nil
  end

  it "計測不能なら正しいパスワードでもログインさせない" do
    allow(RateLimitCounter).to receive(:transaction).and_raise(ActiveRecord::StatementInvalid)
    login(user.email, user.password)
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to have_key("error")
    expect(response.headers["Authorization"]).to be_nil
  end
end
