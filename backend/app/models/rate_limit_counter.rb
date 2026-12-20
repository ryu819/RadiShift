# frozen_string_literal: true

class RateLimitCounter < ApplicationRecord
  class Unavailable < StandardError; end

  EXPIRED_DELETE_BATCH_SIZE = 10

  UPSERT_HITS_SQL = <<~SQL
    INSERT INTO rate_limit_counters (counter_key, hits, expires_at)
    VALUES (?, ?, ?) AS attempt (attempt_key, attempt_hits, attempt_expires_at)
    ON DUPLICATE KEY UPDATE
      hits = IF(expires_at <= ?, attempt.attempt_hits, hits + attempt.attempt_hits),
      expires_at = IF(expires_at <= ?, attempt.attempt_expires_at, expires_at)
  SQL

  class << self
    def increment(key, amount, expires_in:)
      now = Time.current
      hits = transaction do
        connection.exec_update(UPSERT_HITS_SQL, "Rate limit", [key, amount, now + expires_in, now, now])
        where(counter_key: key).lock.pick(:hits)
      end
      raise Unavailable unless hits&.positive?

      started_new_period = hits == 1
      delete_expired_counters(now) if started_new_period
      hits
    rescue ActiveRecord::ActiveRecordError => e
      Rails.logger.warn("Rate limit unavailable: #{e.class}")
      raise Unavailable
    end

    private

    def delete_expired_counters(now)
      expired_counters = where(expires_at: ..now)
      transaction do
        deletable_keys = expired_counters.order(:expires_at).limit(EXPIRED_DELETE_BATCH_SIZE).lock("FOR UPDATE SKIP LOCKED").pluck(:counter_key)
        expired_counters.where(counter_key: deletable_keys).delete_all if deletable_keys.any?
      end
    rescue ActiveRecord::ActiveRecordError => e
      Rails.logger.warn("Rate limit cleanup failed: #{e.class}")
    end
  end
end
