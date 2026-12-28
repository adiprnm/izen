# frozen_string_literal: true

require_relative "database"

module Izen
  # Shallow liveness/readiness probe: the database answers a trivial query.
  # The caller supplies the revision (Izen::Application#revision passes the
  # deployed KAMAL_VERSION); database/migration details are not exposed.
  # Used by `Izen::Application#health`, but callable from a Rake task or a
  # custom route too.
  #
  #   Izen::Health.call(revision: "abc123") # => { status: "ok", revision: "abc123" }
  #   Izen::Health.ok?                      # => true
  module Health
    UNKNOWN_REVISION = "unknown"

    module_function

    def call(revision: UNKNOWN_REVISION)
      healthy = Izen::Database.connection.get_first_value("SELECT 1") == 1

      {
        status:   healthy ? "ok" : "degraded",
        revision: revision
      }
    rescue StandardError => error
      { status: "error", revision: revision, error: error.class.name }
    end

    def ok?
      call[:status] == "ok"
    end
  end
end
