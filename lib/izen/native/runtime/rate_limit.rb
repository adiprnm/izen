# frozen_string_literal: true

module Izen
  # Database-backed fixed-window rate limiter. Mirrors Izen::RateLimit on CRuby
  # so apps can call Izen::RateLimit from lowered code too. The rate_limits
  # table comes from the create_rate_limits migration `izen new` scaffolds.
  module RateLimit
    TABLE = "rate_limits"

    class Repository < Base::Repository
      def hit(key, window:, now: Time.now.utc)
        expires = now + window
        params  = [ key.to_s, sqlite_time(expires), sqlite_time(now), sqlite_time(now), sqlite_time(expires) ]
        row     = find_one(<<~SQL, params)
          INSERT INTO #{TABLE} (key, count, expires_at)
          VALUES (?, 1, ?)
          ON CONFLICT(key) DO UPDATE SET
            count      = CASE WHEN #{TABLE}.expires_at <= ? THEN 1 ELSE #{TABLE}.count + 1 END,
            expires_at = CASE WHEN #{TABLE}.expires_at <= ? THEN ? ELSE #{TABLE}.expires_at END,
            updated_at = datetime('now')
          RETURNING count
        SQL
        row[:count].to_i
      end

      def count(key)
        row = find_one("SELECT count FROM #{TABLE} WHERE key = ? LIMIT 1", [ key.to_s ])
        row ? row[:count].to_i : 0
      end

      def clear(key)
        db.execute("DELETE FROM #{TABLE} WHERE key = ?", [ key.to_s ])
      end

      def sweep(now: Time.now.utc)
        db.execute("DELETE FROM #{TABLE} WHERE expires_at < ?", [ sqlite_time(now) ])
      end
    end

    class << self
      def repository
        @repository ||= Repository.new
      end

      def ensure_table!
        Database.connection.execute(<<~SQL)
          CREATE TABLE IF NOT EXISTS #{TABLE} (
            key        TEXT PRIMARY KEY,
            count      INTEGER NOT NULL DEFAULT 0,
            expires_at TEXT NOT NULL,
            updated_at TEXT NOT NULL DEFAULT (datetime('now'))
          );
        SQL
        Database.connection.execute(
          "CREATE INDEX IF NOT EXISTS index_#{TABLE}_on_expires_at ON #{TABLE} (expires_at);"
        )
      end

      def allow?(key, limit:, window: 60, now: Time.now.utc)
        count = repository.hit(key, window: window, now: now)
        repository.sweep(now: now) if count == 1
        count <= limit.to_i
      end

      def count(key)
        repository.count(key)
      end

      def clear(key)
        repository.clear(key)
      end

      def sweep(now: Time.now.utc)
        repository.sweep(now: now)
      end

      def reset!
        @repository = nil
      end
    end
  end
end
