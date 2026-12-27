# frozen_string_literal: true

require_relative "../static"

module Izen
  module Storage
    # Serves a local service's directory at its URL prefix, mapping
    # /uploads/<key> to <path>/<key>. Rack::Static cannot express that (its
    # URL prefix is kept as part of the on-disk path), so this delegates to
    # Izen::Static, which rewrites PATH_INFO and falls through to the app on a
    # missing file.
    class Static < Izen::Static
    end
  end
end
