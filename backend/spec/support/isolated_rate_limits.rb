# frozen_string_literal: true

RSpec.shared_context "回数制限をテストごとに分ける" do
  let(:counter_prefix) { "spec:#{SecureRandom.hex}:" }
  let(:spec_counters) { RateLimitCounter.where("counter_key LIKE ?", "#{counter_prefix}%") }

  before do
    allow(RateLimitCounter).to receive(:increment).and_wrap_original do |increment, key, amount, expires_in:|
      spec_counters.scoping { increment.call("#{counter_prefix}#{key}", amount, expires_in:) }
    end
  end

  after { spec_counters.delete_all }
end
