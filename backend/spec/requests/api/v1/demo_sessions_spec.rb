# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::DemoSessions", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  describe "POST /api/v1/demo_session" do
    let(:demo_limit) { 20 }
    let(:demo_period) { 1.hour }
    let(:login_limit) { 10 }

    before do
      allow(DemoDataBuilder).to receive(:call) do |demo_environment:|
        facility = create(
          :facility,
          demo_environment: demo_environment
        )

        admin_user = create(
          :user,
          :admin,
          facility: facility,
          demo_environment: demo_environment
        )

        {
          facility: facility,
          admin_user: admin_user
        }
      end
    end

    it "デモ環境を作成してログインできる" do
      expect { post api_v1_demo_session_path }.to change { DemoEnvironment.count }.by(1)
      body = JSON.parse(response.body)
      expect(response).to have_http_status(:created)
      expect(response.headers["Authorization"]).to be_present
      expect(body["message"]).to eq("デモを開始しました。")
    end

    it "デモ開始ごとに新しいデモ環境を作る" do
      expect do
        2.times do
          post api_v1_demo_session_path
        end
      end.to change { DemoEnvironment.count }.by(2)
    end

    it "回数を記録できないときはデモ環境もJWTも作成しない" do
      allow(RateLimitCounter).to receive(:transaction).and_raise(ActiveRecord::LockWaitTimeout)
      expect { post api_v1_demo_session_path }.not_to change { DemoEnvironment.count }
      expect(response).to have_http_status(:service_unavailable)
      expect(response.headers["Authorization"]).to be_nil
      expect(DemoDataBuilder).not_to have_received(:call)
    end

    it "上限に達しても最初の開始から1時間で再開する" do
      freeze_time
      started_at = Time.current
      post api_v1_demo_session_path
      travel demo_period / 2
      (demo_limit - 1).times { post api_v1_demo_session_path }
      expect(response).to have_http_status(:created)
      travel_to started_at + demo_period - 1.second
      post api_v1_demo_session_path
      expect(response).to have_http_status(:too_many_requests)
      travel 1.second
      expect { post api_v1_demo_session_path }.to change { DemoEnvironment.count }.by(1)
      expect(response).to have_http_status(:created)
    end

    it "ログインとデモ開始で互いの枠を消費しない" do
      user = create(:user)
      login_limit.times { login_and_get_token(user) }
      expect(response).to have_http_status(:ok)
      demo_limit.times { post api_v1_demo_session_path }
      expect(response).to have_http_status(:created)
      login_and_get_token(user)
      expect(response).to have_http_status(:too_many_requests)
      expect(login_and_get_token(create(:user))).to be_present
    end

    it "デモデータ作成に失敗した時はデモ環境を残さない" do
      allow(DemoDataBuilder).to receive(:call).and_raise(ActiveRecord::RecordInvalid)
      expect { post api_v1_demo_session_path }.not_to change { DemoEnvironment.count }
    end

    it "20回目の生成が失敗しても次のデモは拒否し、通常ログインは許可する" do
      (demo_limit - 1).times { post api_v1_demo_session_path }
      allow(DemoDataBuilder).to receive(:call).and_raise(ActiveRecord::RecordInvalid)
      post api_v1_demo_session_path
      expect(response).to have_http_status(:unprocessable_content)

      allow(DemoDataBuilder).to receive(:call).and_call_original
      expect { post api_v1_demo_session_path }.not_to change { DemoEnvironment.count }
      expect(response).to have_http_status(:too_many_requests)
      expect(DemoDataBuilder).to have_received(:call).exactly(demo_limit).times
      expect(login_and_get_token(create(:user))).to be_present
      expect(response).to have_http_status(:ok)
    end

    context "IPが変わっても上限を超えた時" do
      it "21回目を拒否してデモを作らない" do
        demo_limit.times do
          post api_v1_demo_session_path,
               env: { "REMOTE_ADDR" => "203.0.113.1" }
        end

        expect(response).to have_http_status(:created)

        2.times do
          expect { post api_v1_demo_session_path, env: { "REMOTE_ADDR" => "203.0.113.2" } }.not_to change { DemoEnvironment.count }
          expect(response).to have_http_status(:too_many_requests)
          expect(response.headers["Authorization"]).to be_nil
        end
        expect(DemoDataBuilder).to have_received(:call).exactly(demo_limit).times
      end
    end
  end
end
