# frozen_string_literal: true

# Izen — a lightweight, module-first core for Roda + SQLite apps (no ORM).
#
# The name comes from "Rubizen" (Ruby Zen): the core is small, plain Ruby and
# deliberately boring. See README.md for the full story.
module Izen
  class << self
    # Host application root: where config/database.yaml, migrations/, app/
    # (including the views) and storage/ live. Defaults to the current working
    # directory so the gem works without configuration when the app runs from
    # its own root.
    attr_writer :root

    def root
      @root ||= Dir.pwd
    end

    def configure
      yield self
    end
  end
end

require "izen/version"

require "izen/dotenv"
require "izen/encryptor"
require "izen/http"
require "izen/config"
require "izen/database"
require "izen/storage"
require "izen/client_ip"
require "izen/slug"
require "izen/sanitizer"
require "izen/assets"
require "izen/health"
require "izen/backup"
require "izen/request_cache"

require "izen/base/types"
require "izen/base/format"
require "izen/base/model"
require "izen/base/contract"
require "izen/base/repository"
require "izen/rate_limit"
require "izen/base/controller"
require "izen/base/session"
require "izen/base/session_plugin"
require "izen/hmac"
require "izen/challenge"
require "izen/scheduler"
require "izen/base/job"
require "izen/base/batcher"
require "izen/base/mailer"

require "izen/application"

require "izen/cli"
