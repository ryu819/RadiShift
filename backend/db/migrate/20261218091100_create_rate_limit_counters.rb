# frozen_string_literal: true

class CreateRateLimitCounters < ActiveRecord::Migration[8.1]
  def change
    create_table :rate_limit_counters, primary_key: :counter_key, id: :string, collation: "utf8mb4_0900_bin" do |t|
      t.integer :hits, null: false
      t.datetime :expires_at, null: false, precision: 6
      t.index :expires_at
    end
  end
end
