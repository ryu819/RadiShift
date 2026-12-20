# frozen_string_literal: true

require "rails_helper"

RSpec.describe RateLimitCounter do
  let(:key) { SecureRandom.hex }
  let(:counter_period) { 10.minutes }

  def increment(name = key)
    RateLimitCounter.increment(name, 1, expires_in: counter_period)
  end

  it "同じ接続で続けて加算しても、毎回その試行の回数を返す" do
    RateLimitCounter.cache do
      expect(increment).to eq(1)
      expect(increment).to eq(2)
    end
  end

  it "各期間の初回だけ期限切れを10件まで削除し、期限内の回数は残す" do
    batch_size = RateLimitCounter::EXPIRED_DELETE_BATCH_SIZE
    keys = Array.new(batch_size + 2) { SecureRandom.hex }
    keys.each { |name| RateLimitCounter.create!(counter_key: name, hits: 1, expires_at: 1.day.ago) }
    stale = RateLimitCounter.where(counter_key: keys)
    expect { increment }.to change { stale.count }.from(batch_size + 2).to(2)
    expect { increment }.not_to change { stale.count }
    expect { increment(SecureRandom.hex) }.to change { stale.count }.from(2).to(0)
    expect(increment).to eq(3)
  end

  it "期限切れの削除に失敗しても確定した回数を返し、二重加算しない" do
    allow(RateLimitCounter).to receive(:where).and_call_original
    allow(RateLimitCounter).to receive(:where).with(expires_at: anything).and_raise(ActiveRecord::LockWaitTimeout)
    expect(increment).to eq(1)
    expect(increment).to eq(2)
  end
end
