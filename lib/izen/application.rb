# frozen_string_literal: true

require "roda"
require "rack/method_override"
require "logger"
require "json"

require_relative "base/session_plugin"
require_relative "client_ip"
require_relative "helpers"
require_relative "health"
require_relative "rate_limit"
require_relative "request_cache"
require_relative "storage"
require_relative "static"

module Izen
  # Base Roda application every Izen project subclasses.
  #
  # It wires the plugins a generated app always needs — template rendering,
  # flash messages and the signed-cookie session — and anchors their paths and
  # cookie key to the host application root (Izen.root). The subclass only has to
  # declare its routes:
  #
  #   class App < Izen::Application
  #     route do |r|
  #       r.get("health") { health }
  #       r.root { view("home") }
  #     end
  #   end
  #
  # Plugins are configured in .inherited rather than in this class body so the
  # app directory (Izen.root/app, which holds the views) is resolved *after*
  # the host app calls Izen.configure, not when the gem is first required.
  #
  # :all_verbs adds the r.put / r.delete / r.patch matchers (Roda only ships
  # r.get and r.post), and Rack::MethodOverride lets an HTML form — which can
  # only POST — reach them with a hidden `_method` field (or the
  # X-HTTP-Method-Override header).
  #
  # It also installs a set of production defaults an app can override:
  #
  # - security headers (nosniff / frame denial / referrer policy),
  # - friendly 404 and 500 pages that log the backtrace (override
  #   #render_not_found_page / #render_error_page, or add the optional
  #   `app/errors/not_found.erb` / `app/errors/error.erb` views),
  # - one access log line per request (#logger, override to customize),
  # - a per-request cache (`Izen::RequestCache`),
  # - static files from `public/` served at `/` (including built assets),
  # - #health (JSON probe of the database and schema) and #rotate_session!.
  class Application < Roda
    include Helpers

    # Headers stamped on every response, including error pages.
    SECURITY_HEADERS = {
      "x-content-type-options" => "nosniff",
      "x-frame-options"        => "DENY",
      "referrer-policy"        => "strict-origin-when-cross-origin"
    }.freeze

    # Path prefixes the access log skips: static assets and the storage mount,
    # which the server logs (or serves) itself.
    QUIET_PATHS = %w[/assets/ /vendor/ /uploads/ /favicon].freeze

    class << self
      def inherited(subclass)
        super

        subclass.opts[:root] = Izen.root
        subclass.plugin :all_verbs
        subclass.plugin :halt
        subclass.plugin :render, views: "app"
        subclass.plugin :flash
        subclass.plugin :memory_session, key: "#{session_key(subclass)}_session"
        subclass.use Rack::MethodOverride
        mount_public(subclass)
        mount_storage(subclass)
        install_defaults(subclass)
      end

      private

      # Wires the plugins and hooks behind the production defaults. An app can
      # override any of them by calling the plugin again with its own block.
      def install_defaults(subclass)
        subclass.plugin :default_headers, SECURITY_HEADERS
        subclass.plugin :hooks

        subclass.plugin :not_found do
          response.status = 404
          render_not_found_page
        end

        subclass.plugin :error_handler do |error|
          logger.error(
            "[error] #{request.request_method} #{request.path_info} -> " \
            "#{error.class}: #{error.message}\n#{Array(error.backtrace).first(15).join("\n")}"
          )
          response.status = 500
          render_error_page(error)
        end

        subclass.before do
          @request_started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          Izen::RequestCache.begin!
        end

        subclass.after do |res|
          Izen::RequestCache.end!
          log_access(res ? res[0] : 500)
        end
      end

      # Serves `public/` at the application root, so static files (including
      # the fingerprinted assets from `izen assets build`) are reachable without
      # a route. Missing files fall through to the app's routes.
      def mount_public(subclass)
        subclass.use Izen::Static, root: File.join(Izen.root, "public"), url_prefix: "/"
      end

      # Serves the local storage directory (`storage/uploads` by default) at the
      # configured URL (`/uploads`), so uploaded files are reachable without a
      # route. Skipped when the active service is not on-disk (a CDN or remote
      # backend), in which case #url points at that service directly.
      def mount_storage(subclass)
        url = Izen::Storage.public_url
        dir = Izen::Storage.public_dir
        return unless url && dir

        subclass.use Izen::Storage::Static, url_prefix: url, root: dir
      end

      # Cookie name for the session, derived from the subclass name so two apps
      # in the same browser do not share a session: App -> app_session.
      def session_key(subclass)
        name = subclass.name.to_s.split("::").last
        return "izen" if name.empty?

        name.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      end
    end

    # Application logger. Outbound clients and the error handler use it. It
    # prefers the Rack server's logger (`env["rack.logger"]`, e.g. one a
    # framework or server installed) so log lines share a single sink instead
    # of a second writer competing with the server's; otherwise it falls back
    # to a stdout Logger. Override to point somewhere else entirely.
    def logger
      server_logger || app_logger
    end

    # The request-scoped server logger, or nil outside a request / when the
    # server provides none.
    def server_logger
      env["rack.logger"] if defined?(@_request) && @_request
    rescue StandardError
      nil
    end

    def app_logger
      @app_logger ||= Logger.new($stdout, level: ENV["APP_ENV"] == "test" ? Logger::ERROR : Logger::INFO)
    end

    # Optional structured access log. Off by default because Rack servers and
    # `rackup` already log requests (Rack::CommonLogger, Puma); enable with
    # `IZEN_ACCESS_LOG=1`. Static assets and the storage mount are never logged.
    def log_access(status)
      return unless ENV["IZEN_ACCESS_LOG"] == "1"
      return if quiet_path?(env["PATH_INFO"])

      started  = @request_started_at
      duration = started ? ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round(1) : nil
      suffix   = duration ? " #{duration}ms" : ""
      logger.info("[izen] #{env["REQUEST_METHOD"]} #{env["PATH_INFO"]} #{status}#{suffix}")
    rescue StandardError
      nil
    end

    # Friendly 404 page. Renders the optional `errors/not_found` view; when the
    # app has none, returns nil so Roda keeps its default empty 404 body (which
    # also keeps source/native parity). Override to use a layout or another view.
    def render_not_found_page
      return unless view_exists?("errors/not_found")

      view("errors/not_found", layout: nil)
    rescue StandardError
      nil
    end

    # Friendly 500 page. Renders the optional `errors/error` view; when the app
    # has none, returns nil (empty body). The exception has already been logged.
    def render_error_page(_error)
      return unless view_exists?("errors/error")

      view("errors/error", layout: nil)
    rescue StandardError
      nil
    end

    # Public URL for a built asset from `assets/`, e.g.
    # `asset_path("application.css")` => "/assets/application-1a2b3c4d.css".
    # The mapping comes from `public/assets/manifest.json`, written by
    # `izen assets build`.
    def asset_path(name)
      Izen::Assets.path(name)
    end

    # Deployed revision reported by #health. Kamal injects KAMAL_VERSION;
    # override this method to read the revision from another source.
    def revision
      value = ENV["KAMAL_VERSION"].to_s.strip
      value.empty? ? "unknown" : value
    end

    # GET /health — JSON probe for load balancers and uptime monitors. Declare
    # `r.get("health") { health }` in the route block to expose it.
    def health
      result = Izen::Health.call(revision: revision)

      response["content-type"] = "application/json; charset=utf-8"
      response.status          = result[:status] == "ok" ? 200 : 503
      JSON.generate(result)
    end

    # The real client IP behind a reverse proxy (Kamal, Cloudflare, ...). Uses
    # Izen::ClientIP, which walks `X-Forwarded-For` from the right, skipping
    # trusted proxy ranges, and never trusts the forgeable `CF-Connecting-IP`
    # header. Use this instead of `request.ip` for rate limiting and logging.
    def client_ip
      Izen::ClientIP.call(request.env)
    end

    # Enforces a rate limit and halts with 429 (plus Retry-After) when the
    # window is exhausted. By default the key is scoped to the client IP, so
    # the common case is one call:
    #
    #   rate_limit!("login", limit: 10, window: 300)                 # -> "login:<client_ip>"
    #   rate_limit!("magic_link", by: email, limit: 5, window: 900)  # -> "magic_link:<email>"
    #   rate_limit!("webhook", by: false, limit: 300)                # -> "webhook"
    #
    # Callable from a route and, through Base::Controller's delegation, from a
    # controller. The `rate_limits` table comes from the migration scaffolded by
    # `izen new` (or `Izen::RateLimit.ensure_table!`).
    def rate_limit!(key, limit:, window: 60, by: :ip, message: "Too Many Requests")
      scope = by == :ip ? client_ip : (by.nil? || by == false ? nil : by.to_s)
      full  = scope.nil? ? key.to_s : "#{key}:#{scope}"

      return if Izen::RateLimit.allow?(full, limit: limit, window: window)

      request.halt(
        [ 429,
          { "content-type" => "text/plain; charset=utf-8", "retry-after" => window.to_i.to_s },
          [ message ] ]
      )
    end

    # Drops the current session and starts a fresh one, keeping the listed keys
    # (e.g. the guest cart). Call after a successful login to defeat session
    # fixation; the CSRF token (if any) is regenerated as part of the new
    # session.
    def rotate_session!(options = {})
      values                                  = Array(options[:preserve]).to_h { |key| [ key, session[key] ] }.compact
      session.clear
      values.each { |key, value| session[key] = value }
      session
    end

    private

    # Whether a view template exists under the configured render views dir.
    def view_exists?(name)
      views = self.class.opts[:render][:views].to_s
      base  = views.start_with?("/") ? views : File.join(Izen.root, views)
      File.file?(File.join(base, "#{name}.erb"))
    end

    def quiet_path?(path)
      QUIET_PATHS.any? { |prefix| path.to_s.start_with?(prefix) }
    end
  end
end
