# frozen_string_literal: true

require "sqlite3"
require "monitor"
require_relative "../generated/database_config"

# CRuby build of the generated project's database layer.
#
# The sqlite3 gem is used for development and for the request-cycle tests; the
# Spinel build swaps this file for `spinel/database_spinel.rb` (FFI adapter).
# The storage paths are baked into generated/database_config.rb at generation
# time (YAML is unavailable under Spinel).
class SqliteCrubyAdapter
  def initialize(path)
    @db      = SQLite3::Database.new(path, results_as_hash: true)
    @monitor = Monitor.new
  end

  def execute(sql, params = [])
    @monitor.synchronize { @db.execute(sql, params) }
  end

  def get_first_row(sql, params = [])
    @monitor.synchronize { @db.get_first_row(sql, params) }
  end

  def get_first_value(sql, params = [])
    @monitor.synchronize { @db.get_first_value(sql, params) }
  end

  def transaction(&block)
    @monitor.synchronize { @db.transaction(&block) }
  end

  def execute_batch(sql)
    @monitor.synchronize { @db.execute_batch(sql) }
  end

  def close
    @monitor.synchronize { @db.close }
  end
end

# Owns one SQLite connection per thread (see Izen::Database).
module Database
  # Thread-local key for the per-thread connection, matching Izen::Database.
  THREAD_KEY = :database_connection

  class << self
    # The app root. The native binary runs with the app as its working
    # directory, so a relative path is the root (`Izen::Database.root`).
    def root
      "."
    end

    def env
      ENV.fetch("APP_ENV", "development")
    end

    def path
      DatabaseConfig::PATHS.fetch(env, DatabaseConfig::DEFAULT_PATH)
    end

    # One connection per thread: the server runs a thread per client
    # connection and SQLite connections are not safe to share. A single global
    # connection serialised every query behind one mutex.
    def connection
      conn = Thread.current[THREAD_KEY]
      return conn if conn

      conn                       = connect
      Thread.current[THREAD_KEY] = conn
      conn
    end

    def connect
      directory = File.dirname(path)
      Dir.mkdir(directory) unless File.directory?(directory)
      db        = SqliteCrubyAdapter.new(path)
      db.execute("PRAGMA busy_timeout = 5000")
      db.execute("PRAGMA journal_mode = WAL")
      db.execute("PRAGMA foreign_keys = ON")
      db
    end

    def migrate!
      directory = File.dirname(path)
      Dir.mkdir(directory) unless File.directory?(directory)
      fresh     = application_table_count.zero?

      # Same shape as the CLI's ledger so `izen migration migrate/status` reads
      # the rows recorded here.
      connection.execute_batch(<<~SQL)
        CREATE TABLE IF NOT EXISTS schema_migrations (
          version    INTEGER NOT NULL PRIMARY KEY,
          applied_at TEXT    NOT NULL DEFAULT (datetime('now'))
        );
      SQL
      connection.execute_batch(File.read("db/schema.sql"))
      apply_schema_upgrades
      record_schema_migrations(fresh)
    end

    # schema.sql is idempotent CREATE ... IF NOT EXISTS, so on an existing
    # database it adds new tables/indexes but never a column added to a table
    # that already exists. Replay those column additions from the generated
    # migration diff (SchemaUpgrades).
    def apply_schema_upgrades
      SchemaUpgrades::UPGRADES.each do |upgrade|
        upgrade[:columns].each do |table, column, definition|
          next unless table_exists?(table)
          next if column_exists?(table, column)

          connection.execute("ALTER TABLE #{quote_identifier(table)} ADD COLUMN #{definition}")
        end
      end
    end

    # Records a version once its schema objects exist. A brand-new database
    # records every version (schema.sql just built the final schema); an
    # existing database records only versions whose introduced tables, columns
    # and indexes are present, so a later `izen migration migrate` does not
    # re-run an ALTER that already happened. Data-only migrations are recorded
    # on a fresh install only.
    def record_schema_migrations(fresh)
      SchemaUpgrades::UPGRADES.each do |upgrade|
        object_count = upgrade[:tables].length + upgrade[:columns].length + upgrade[:indexes].length
        next if !fresh && object_count.zero?
        next unless upgrade_objects_present?(upgrade)

        connection.execute(
          "INSERT OR IGNORE INTO schema_migrations (version) VALUES (?)", [ upgrade[:version] ]
        )
      end
    end

    def upgrade_objects_present?(upgrade)
      upgrade[:tables].all? { |table| table_exists?(table) } &&
        upgrade[:indexes].all? { |index| index_exists?(index) } &&
        upgrade[:columns].all? do |table, column, _definition|
          table_exists?(table) && column_exists?(table, column)
        end
    end

    def application_table_count
      connection.get_first_value(
        "SELECT COUNT(*) FROM sqlite_master " \
        "WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name <> 'schema_migrations'"
      ).to_i
    end

    def table_exists?(name)
      connection.get_first_value(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?", [ name ]
      ).to_i.positive?
    end

    def column_exists?(table, column)
      connection.get_first_value(
        "SELECT COUNT(*) FROM pragma_table_info(?) WHERE name = ?", [ table, column ]
      ).to_i.positive?
    end

    def index_exists?(name)
      connection.get_first_value(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = ?", [ name ]
      ).to_i.positive?
    end

    def quote_identifier(name)
      "\"" + name.to_s.gsub("\"", "\"\"") + "\""
    end

    def disconnect
      conn = Thread.current[THREAD_KEY]
      return unless conn

      Thread.current[THREAD_KEY] = nil
      conn.close
    end
  end
end
