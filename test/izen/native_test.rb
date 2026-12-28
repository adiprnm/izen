# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "rbconfig"
require "socket"
require "zlib"
require "izen/native"

# The generated Spinel project reopens top-level constants (`App`, `Base`,
# `Rack::Utils`, `SecureRandom`, ...), so it is exercised in a subprocess
# instead of inside the test process.
class NativeTest < Minitest::Test
  include TestSupport::Scaffold

  DRIVER       = <<~'RUBY'
    # frozen_string_literal: true
    ENV["APP_ENV"] = "test"
    root = ARGV[0]
    Dir.chdir(root)
    require File.join(root, "app.rb")
    Database.migrate!

    def req(method, path, query = "", body = "", headers = {})
      App.new.call(Request.new(method, path, query, body, headers))
    end

    def check(label, condition)
      puts "#{condition ? 'ok' : 'FAIL'} #{label}"
      exit 1 unless condition
    end

    form = { "content-type" => "application/x-www-form-urlencoded" }

    check "root",            req("GET", "/").body.include?("Hello from Demo")
    check "schema versions recorded",
      Database.connection.get_first_value("SELECT COUNT(*) FROM schema_migrations").to_i >= 2
    asset_url = App.new.asset_path("application.css")
    check "asset path",      asset_url.start_with?("/assets/application-")
    served_asset = StaticFile.serve(Request.new("GET", asset_url, "", "", {}))
    check "asset served",    !served_asset.nil? && served_asset.status == 200 && served_asset.file? && File.read(served_asset.file_path).include?("font-family")
    check "asset no noindex", served_asset["X-Robots-Tag"].nil?
    vendor_asset = StaticFile.serve(Request.new("GET", "/vendor/demo.js", "", "", {}))
    check "vendor served",   !vendor_asset.nil? && vendor_asset.status == 200
    check "vendor noindex",  vendor_asset["X-Robots-Tag"] == "noindex"
    index = req("GET", "/widgets").body
    check "index",           index.include?("Tambah data")
    check "layout raw",      index.include?("<h1>Widget</h1>")
    check "layout escaped",  !index.include?("&lt;h1&gt;")
    check "new form",        req("GET", "/widgets/new").status == 200
    check "create redirect", req("POST", "/widgets", "", "name=Bolt&price=42&description=x", form).status == 302
    check "list has row",    req("GET", "/widgets").body.include?("Bolt")
    check "show",            req("GET", "/widgets/1").body.include?("42")
    check "update",          req("POST", "/widgets/1", "", "_method=put&name=Bolt+2&price=43&description=y", form).status == 302
    check "updated",         req("GET", "/widgets").body.include?("Bolt 2")
    check "validation",      req("POST", "/widgets", "", "name=&price=1&description=z", form).body.include?("wajib diisi")
    check "delete",          req("POST", "/widgets/1", "", "_method=delete", form).status == 302
    check "deleted",         !req("GET", "/widgets").body.include?("Bolt")
    check "not found",       req("GET", "/nope").status == 404

    # Rack::Response#write (used by `json_response` on the 401 path).
    written = Response.new
    written.status = 401
    written.write('{"error":"Unauthorized"}')
    written.write("!")
    check "response write",   written.status == 401 && written.body == '{"error":"Unauthorized"}!'

    # `request.halt` must not carry an empty-string body: the dispatcher only
    # overwrites the response body when `halt.body` is truthy, and "" is truthy.
    def halted(status = nil, message = :none)
      request = Request.new("GET", "/", "", "", {})
      message == :none ? request.halt(status) : request.halt(status, message)
      nil
    rescue Halt => e
      e
    end

    check "halt defaults",     !halted.nil? && halted.status.nil? && halted.body.nil?
    check "halt status only",  halted(403).status == 403 && halted(403).body.nil?
    check "halt with message", halted(403, "nope").body == "nope"

    # CSRF enforcement: the generated route table calls `check_csrf!` on every
    # non-/api/ request, so the runtime must actually verify the token.
    class CsrfHarness
      include Helpers
      attr_accessor :request, :session
    end

    def csrf_status(session, method, path, body, headers = { "content-type" => "application/x-www-form-urlencoded" })
      harness         = CsrfHarness.new
      harness.session = session
      harness.request = Request.new(method, path, "", body, headers)
      begin
        harness.check_csrf!
        nil
      rescue Halt => e
        e.status
      end
    end

    check "csrf safe method",     csrf_status({ "csrf" => "abc" }, "GET", "/widgets", "").nil?
    check "csrf missing rejected", csrf_status({ "csrf" => "abc" }, "POST", "/widgets", "name=x") == 403
    check "csrf wrong rejected",   csrf_status({ "csrf" => "abc" }, "POST", "/widgets", "name=x&_csrf=zzz") == 403
    check "csrf no session",       csrf_status({}, "POST", "/widgets", "name=x&_csrf=abc") == 403
    check "csrf field accepted",   csrf_status({ "csrf" => "abc" }, "POST", "/widgets", "name=x&_csrf=abc").nil?
    check "csrf roda field",       csrf_status({ "csrf" => "abc" }, "POST", "/widgets", "name=x&authenticity_token=abc").nil?
    check "csrf header accepted",  csrf_status({ "csrf" => "abc" }, "POST", "/widgets", "", { "content-type" => "application/x-www-form-urlencoded", "x-csrf-token" => "abc" }).nil?

    # App-wide CSRF guard (Izen::Helpers#verify_csrf! parity).
    def verify_csrf_status(session, method, path, body, headers = { "content-type" => "application/x-www-form-urlencoded" })
      harness         = CsrfHarness.new
      harness.session = session
      harness.request = Request.new(method, path, "", body, headers)
      begin
        harness.verify_csrf!(harness.request)
        nil
      rescue Halt => e
        e.status
      end
    end

    check "verify_csrf safe",      verify_csrf_status({ "csrf" => "abc" }, "GET", "/widgets", "").nil?
    check "verify_csrf missing",   verify_csrf_status({ "csrf" => "abc" }, "POST", "/widgets", "name=x") == 403
    check "verify_csrf field",     verify_csrf_status({ "csrf" => "abc" }, "POST", "/widgets", "name=x&_csrf=abc").nil?
    check "verify_csrf header",    verify_csrf_status({ "csrf" => "abc" }, "POST", "/widgets", "", { "content-type" => "application/x-www-form-urlencoded", "x-csrf-token" => "abc" }).nil?

    # Generic helpers mirrored from Izen::Helpers.
    formatted = CsrfHarness.new
    check "helper presence",       formatted.presence("  x  ") == "x"
    check "helper simple_format",  formatted.simple_format("a\n\nb") == "<p>a</p><p>b</p>"
    check "helper parse_datetime", formatted.parse_datetime("2026-01-02 03:04:05") == Time.utc(2026, 1, 2, 3, 4, 5)
    check "helper bad datetime",   formatted.parse_datetime("nope").nil?
    check "helper safe_custom_css", !formatted.safe_custom_css("a</style>b").include?("</style>")
    formatted.request = Request.new("GET", "/canonical", "", "", { "host" => "Example.org:3000" })
    check "helper request_host",   formatted.request_host == "example.org"
    ENV["APP_URL"] = "https://native.test"
    check "helper absolute_url",   formatted.absolute_url("/x") == "https://native.test/x"
    check "helper canonical_url",  formatted.canonical_url == "https://native.test/canonical"
    ENV.delete("APP_URL")

    uuid = SecureRandom.uuid
    check "uuid shape", uuid.match?(/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/)
    check "uuid distinct", SecureRandom.uuid != uuid

    # Izen::RateLimit in the native runtime.
    Izen::RateLimit.ensure_table!
    Izen::RateLimit.clear("native:rl")
    check "rate limit allows", Izen::RateLimit.allow?("native:rl", limit: 2, window: 60)
    check "rate limit counts", Izen::RateLimit.allow?("native:rl", limit: 2, window: 60) && Izen::RateLimit.count("native:rl") == 2
    check "rate limit denies", !Izen::RateLimit.allow?("native:rl", limit: 2, window: 60)
    Izen::RateLimit.clear("native:rl")
    check "rate limit clears", Izen::RateLimit.count("native:rl").zero?
    rl_now = Time.now.utc
    Izen::RateLimit.allow?("native:sweep", limit: 5, window: 60, now: rl_now)
    Izen::RateLimit.sweep(now: rl_now + 61)
    check "rate limit sweeps", Izen::RateLimit.count("native:sweep").zero?

    # Izen::HMAC mirrors the CRuby hex digest over the session secret.
    hmac = Izen::HMAC.hex("abc")
    check "hmac hex", hmac.match?(/\A[0-9a-f]{64}\z/)
    check "hmac stable", Izen::HMAC.hex("abc") == hmac && Izen::HMAC.hex("abd") != hmac

    # Izen::Challenge round-trips on the native runtime.
    challenge = Izen::Challenge.generate(now: Time.now)
    answer    = Izen::Challenge.answer_for(challenge["operator"], challenge["left"], challenge["right"])
    check "challenge payload", Izen::Challenge.session_payload(challenge).keys.sort == %w[answer_hash issued_at nonce]
    check "challenge accepts", Izen::Challenge.verify(challenge, answer.to_s, now: Time.at(challenge["issued_at"].to_i + 2)).nil?
    check "challenge wrong",   Izen::Challenge.verify(challenge, (answer + 1).to_s, now: Time.at(challenge["issued_at"].to_i + 2)) == :wrong
    check "challenge fast",    Izen::Challenge.verify(challenge, answer.to_s, now: Time.at(challenge["issued_at"].to_i + 1)) == :too_fast
    check "challenge expired", Izen::Challenge.verify(challenge, answer.to_s, now: Time.at(challenge["issued_at"].to_i + 7201)) == :expired

    request = Request.new("GET", "/", "", "", { "cf-connecting-ip" => "198.51.100.7", "x-forwarded-for" => "203.0.113.9, 10.0.0.1", "hx-request" => "true" })
    check "env rack keys",   request.env["HTTP_CF_CONNECTING_IP"] == "198.51.100.7" && request.env["HTTP_HX_REQUEST"] == "true"
    check "ip first xff",    request.ip == "203.0.113.9"
    check "sqlite_time",     Base::Repository.new.sqlite_time(Time.utc(2026, 8, 13, 5, 56, 57)) == "2026-08-13 05:56:57.000000"
    check "http const",      HTTP.equal?(Izen::HTTP)
    check "sha512",          SHA512.hexdigest("abc") == "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"
    check "sha512 block",    SHA512.hexdigest("x" * 200) == "ef978e23dc520404ae16fd17bde9ee5945610d671551d6863a5ffbc99433fc726726e51f989b886191be9325b8f8b03b1a63fe3e5eff23d126c2f41f07d2bf87"

    widget = Widget::Model.new(name: "a", price: 1, description: "d")
    widget.name = "b"
    check "model setter",     widget.name == "b"

    puts "ALL OK"
  RUBY
  # Minimal app with no module views: only the root route and the layout.
  PLAIN_DRIVER = <<~'RUBY'
    # frozen_string_literal: true
    ENV["APP_ENV"] = "test"
    root = ARGV[0]
    Dir.chdir(root)
    require File.join(root, "app.rb")
    Database.migrate!

    body = App.new.call(Request.new("GET", "/", "", "", {})).body
    puts(body.include?("Hello from Demo") ? "ALL OK" : "FAIL")
  RUBY
  # The generated boot must replay top-level `ENV[...] = ...` assignments from
  # the source app.rb, so a timezone set there actually reaches libc's clock.
  TZ_DRIVER    = <<~'RUBY'
    # frozen_string_literal: true
    ENV["APP_ENV"] = "test"
    root = ARGV[0]
    Dir.chdir(root)
    require File.join(root, "app.rb")

    def check(label, condition)
      puts "#{condition ? 'ok' : 'FAIL'} #{label}"
      exit 1 unless condition
    end

    check "env assignment replayed", ENV["TZ"] == "Asia/Jakarta"
    check "timezone offset applied",  Time.now.utc_offset == 7 * 3600
    puts "ALL OK"
  RUBY

  STORAGE_DRIVER = <<~'RUBY'
    # frozen_string_literal: true
    ENV["APP_ENV"] = "test"
    root = ARGV[0]
    Dir.chdir(root)
    require File.join(root, "app.rb")

    def check(label, condition)
      puts "#{condition ? 'ok' : 'FAIL'} #{label}"
      exit 1 unless condition
    end

    key = Storage.store({ filename: "avatar.png", tempfile: StringIO.new("bytes") })
    check "store key", key.match?(/\A\d{4}\/\d{2}\/[0-9a-f]{32}\.png\z/)
    check "read",      Storage.read(key) == "bytes"
    check "exist",     Storage.exist?(key)
    check "url",       Storage.url(key) == "/uploads/#{key}"

    served = StaticFile.serve(Request.new("GET", "/uploads/#{key}", "", "", {}))
    check "served", !served.nil? && served.status == 200 && served.file? && File.read(served.file_path) == "bytes"

    check "delete", Storage.delete(key)
    check "gone",   !Storage.exist?(key)

    # The baked config can select another backend: STORAGE_SERVICE overrides the
    # service name and the S3_* vars carry the settings (secrets stay in env).
    ENV["STORAGE_SERVICE"] = "s3"
    ENV["S3_BUCKET"]       = "bucket"
    check "s3 backend",   Storage.backend == Storage::S3
    check "s3 not served", Storage.public_url.nil?
    check "s3 bucket",    Storage::S3.bucket == "bucket"
    check "s3 key",       Storage::S3.object_key("a/b.png") == "a/b.png"

    ENV["S3_PUBLIC_URL"] = "https://cdn.example.com/"
    check "s3 public url", Storage::S3.url("a.png") == "https://cdn.example.com/a.png"
    puts "ALL OK"
  RUBY

  def test_generates_a_runnable_project_from_a_scaffolded_app
    Dir.mktmpdir("izen-native") do |dir|
      source = scaffold_project(dir)
      vendor = File.join(source, "public", "vendor", "demo.js")
      FileUtils.mkdir_p(File.dirname(vendor))
      File.write(vendor, "console.log(1);")
      out    = File.join(dir, "native")

      Izen::Native::Generator.new(source, out).run

      assert File.file?(File.join(out, "app.rb"))
      assert File.file?(File.join(out, "spin.toml"))
      assert File.file?(File.join(out, "generated", "routes.rb"))
      assert File.file?(File.join(out, "spinel", "sqlite_shim.c"))
      assert File.file?(File.join(out, "db", "schema.sql"))
      assert File.file?(File.join(out, "public", "assets", "manifest.json"))
      assert File.file?(File.join(source, "Dockerfile.native"))
      assert File.file?(File.join(source, "config", "deploy.native.yml"))

      models_rb = File.read(File.join(out, "generated", "models.rb"))
      assert_includes models_rb, "class Model < Base::Model"
      # Attributes are mirrored into real ivars so custom methods copied from
      # the source (which read `@balance`, …) keep working.
      assert_includes models_rb, "def after_initialize"
      assert_includes models_rb, "@name = @attrs[:name]"
      assert_includes File.read(File.join(out, "generated", "routes.rb")), 'r.segments[0] == "widgets"'

      output = run_driver(out)
      assert_includes output, "ALL OK", "driver output:\n#{output}"
    end
  end

  # A model file may declare several `Base::Model` subclasses (e.g.
  # `Category::Model` plus `Category::Uncategorized`); every one must be
  # emitted, or references like `Category::Uncategorized.new` blow up at
  # runtime.
  def test_generates_every_model_class_declared_in_a_file
    Dir.mktmpdir("izen-native") do |dir|
      path = File.join(dir, "app", "category", "model.rb")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, <<~RUBY)
        module Category
          class Model < Base::Model
            attribute :id, Integer, required: false
          end

          class Uncategorized < Base::Model
            attribute :name, String, default: "Tanpa Kategori"
          end
        end
      RUBY

      models = Izen::Native::Analyzer.new(dir).models(path)

      assert_equal %w[Model Uncategorized], models.map { |model| model[:class] }
    end
  end

  def test_spinel_target_swaps_the_database_adapter
    Dir.mktmpdir("izen-native") do |dir|
      source = scaffold_project(dir)
      out    = File.join(dir, "native")

      Izen::Native::Generator.new(source, out, spinel: true).run

      assert_includes File.read(File.join(out, "app.rb")), 'require_relative "spinel/database_spinel"'
      assert File.file?(File.join(out, "spinel", "sqlite_ffi.rb"))
    end
  end

  def test_refuses_to_overwrite_the_source_app
    Dir.mktmpdir("izen-native") do |dir|
      source = scaffold_project(dir)

      assert_raises(ArgumentError) do
        Izen::Native::Generator.new(source, source).run
      end

      assert File.file?(File.join(source, "app.rb"))
    end
  end

  def test_generates_native_artifacts_when_the_source_has_none
    Dir.mktmpdir("izen-native") do |dir|
      source = scaffold_project(dir)
      out    = File.join(source, "native")
      FileUtils.rm_f(File.join(source, "Dockerfile.native"))
      FileUtils.rm_f(File.join(source, "config", "deploy.native.yml"))
      FileUtils.rm_rf(File.join(source, ".kamal"))

      Izen::Native::Generator.new(source, out).run

      deploy = File.read(File.join(source, "config", "deploy.native.yml"))
      assert_includes deploy, "service: demo-native"
      assert_includes deploy, "app_port: 3000"
      assert_includes deploy, "demo_native_storage:/app/storage"
      assert_includes deploy, 'context: "native"'
      assert_includes deploy, 'dockerfile: "Dockerfile.native"'

      assert File.file?(File.join(source, "Dockerfile.native"))
      assert_includes File.read(File.join(source, ".kamal", "secrets-common")), "SESSION_SECRET=$SESSION_SECRET"
    end
  end

  # `native/` (pack/) is git-ignored, so the native Kamal config must pin the
  # build context explicitly; otherwise Kamal clones the repo and finds no
  # context to build. The context tracks the requested --out directory.
  def test_native_kamal_config_pins_the_build_context
    Dir.mktmpdir("izen-native") do |dir|
      source = scaffold_project(dir)
      out    = File.join(source, "build", "native")
      FileUtils.rm_f(File.join(source, "config", "deploy.native.yml"))

      Izen::Native::Generator.new(source, out).run

      deploy = File.read(File.join(source, "config", "deploy.native.yml"))
      assert_includes deploy, "app_port: 3000"
      assert_includes deploy, 'context: "build/native"'
      assert_includes deploy, 'dockerfile: "Dockerfile.native"'
    end
  end

  # The native HTTP/SMTP clients verify TLS against the system trust store
  # (R2, Midtrans, SMTP); debian:bookworm-slim ships no CA bundle, so the
  # runtime image must install ca-certificates or every HTTPS call fails with
  # "certificate verify failed".
  def test_runtime_image_installs_ca_certificates
    Dir.mktmpdir("izen-native") do |dir|
      source = scaffold_project(dir)
      out    = File.join(dir, "native")

      Izen::Native::Generator.new(source, out).run

      dockerfile = File.read(File.join(source, "Dockerfile.native"))
      assert_includes dockerfile, "ca-certificates"
    end
  end

  def test_generates_a_plain_app_without_module_views
    Dir.mktmpdir("izen-native") do |dir|
      source = scaffold_project(dir, with_module: false)
      out    = File.join(dir, "native")

      Izen::Native::Generator.new(source, out).run

      # Spinel rejects a `case` with no `when` branch, so an app with only a
      # layout must not get one.
      views = File.read(File.join(out, "generated", "views.rb"))
      assert_includes views, 'inner = ""'
      refute_includes views, "case template"

      output = run_driver(out, PLAIN_DRIVER)
      assert_includes output, "ALL OK", "driver output:\n#{output}"
    end
  end

  # app.rb may configure the process environment at the top level; the
  # canonical case is `ENV["TZ"]`, which the CRuby app applies so `Time.now`
  # is local. The generated boot only replays the pieces the analyzer
  # extracts, so those assignments must be carried over too.
  def test_carries_top_level_env_assignments_from_app_rb
    Dir.mktmpdir("izen-native") do |dir|
      source = scaffold_project(dir)
      app_rb = File.join(source, "app.rb")
      File.write(app_rb, File.read(app_rb) + "\nENV[\"TZ\"] = \"Asia/Jakarta\"\n")

      out = File.join(dir, "native")
      Izen::Native::Generator.new(source, out).run

      assert_includes File.read(File.join(out, "generated", "env.rb")), 'ENV["TZ"] = "Asia/Jakarta"'

      requires = File.read(File.join(out, "generated", "requires.rb"))
      assert_operator requires.index('require_relative "env"'),
        :<,
        requires.index('require_relative "constants"'),
        "env must load before constants"

      output = run_driver(out, TZ_DRIVER)
      assert_includes output, "ALL OK", "driver output:\n#{output}"
    end
  end

  def test_compiles_string_and_multi_segment_route_params
    Dir.mktmpdir("izen-native") do |dir|
      source    = scaffold_project(dir, with_module: false)
      routes_rb = File.join(source, "routes.rb")
      routes    = <<~RUBY
        r.on "pages" do
          r.is String do |slug|
            "page:\#{slug}"
          end
        end
        r.get("download", String) do |token|
          "token:\#{token}"
        end
      RUBY
      File.write(routes_rb, File.read(routes_rb).sub("  # cli:module-routes\n", routes))
      out       = File.join(dir, "native")

      Izen::Native::Generator.new(source, out).run

      driver = <<~'RUBY'
        ENV["APP_ENV"] = "test"
        root = ARGV[0]
        Dir.chdir(root)
        require File.join(root, "app.rb")
        Database.migrate!

        page  = App.new.call(Request.new("GET", "/pages/hello", "", "", {})).body
        token = App.new.call(Request.new("GET", "/download/abc123", "", "", {})).body
        puts(page.include?("page:hello") ? "ok page" : "FAIL page: #{page.inspect}")
        puts(token.include?("token:abc123") ? "ok token" : "FAIL token: #{token.inspect}")
        puts "ALL OK"
      RUBY

      output = run_driver(out, driver)
      assert_includes output, "ok page", "driver output:\n#{output}"
      assert_includes output, "ok token", "driver output:\n#{output}"
      assert_includes output, "ALL OK", "driver output:\n#{output}"
    end
  end

  def test_builder_reports_a_missing_spin_executable
    Dir.mktmpdir("izen-native") do |dir|
      source  = scaffold_project(dir)
      builder = Izen::Native::Builder.new(source: source, out: File.join(dir, "native"), spinel_bin: dir)

      error = assert_raises(Izen::Native::SpinNotFound) { builder.build }
      assert_includes error.message, "no spin executable"
    end
  end

  def test_storage_round_trips_and_serves_uploads
    Dir.mktmpdir("izen-native") do |dir|
      source = scaffold_project(dir)
      out    = File.join(dir, "native")

      Izen::Native::Generator.new(source, out).run

      output = run_driver(out, STORAGE_DRIVER)
      assert_includes output, "ALL OK", "driver output:\n#{output}"
    end
  end

  def test_bakes_storage_config_for_the_native_runtime
    Dir.mktmpdir("izen-native") do |dir|
      source = scaffold_project(dir)
      out    = File.join(dir, "native")

      File.write(File.join(source, "config", "storage.yml"), <<~YAML)
        test:
          service: s3
          bucket: demo-bucket
          endpoint: https://example.r2.cloudflarestorage.com
      YAML

      Izen::Native::Generator.new(source, out).run

      config = File.read(File.join(out, "generated", "storage_config.rb"))
      assert_includes config, "module StorageConfig"
      assert_includes config, '"service" => "s3"'
      assert_includes config, '"bucket" => "demo-bucket"'
      assert_includes config, '"path" => "storage/uploads"'
    end
  end

  def test_request_parses_multipart_form_data
    request = File.expand_path("../../lib/izen/native/runtime/request.rb", __dir__)
    driver  = File.join(Dir.mktmpdir("izen-multipart"), "driver.rb")
    File.write(driver, MULTIPART_DRIVER.sub("REQUEST_PATH", request))

    output = IO.popen([ RbConfig.ruby, driver ], err: [ :child, :out ], &:read)
    assert_includes output, "ALL OK", "driver output:\n#{output}"
  end

  def test_request_exposes_content_type
    request = File.expand_path("../../lib/izen/native/runtime/request.rb", __dir__)
    driver  = File.join(Dir.mktmpdir("izen-content-type"), "driver.rb")
    File.write(driver, CONTENT_TYPE_DRIVER.sub("REQUEST_PATH", request))

    output = IO.popen([ RbConfig.ruby, driver ], err: [ :child, :out ], &:read)
    assert_includes output, "ALL OK", "driver output:\n#{output}"
  end

  def test_render_locals_follow_hash_variables_and_helper_returns
    Dir.mktmpdir("izen-locals") do |dir|
      FileUtils.mkdir_p(File.join(dir, "app", "admin", "dashboard"))
      FileUtils.mkdir_p(File.join(dir, "app", "settings"))

      File.write(File.join(dir, "app", "admin", "dashboard", "controller.rb"), <<~RUBY)
        module Admin
          module Dashboard
            class Controller
              def index
                locals = { ranges: [], revenue: 1 }
                locals[:chart_labels] = []
                render("admin/dashboard/index", locals)
              end
            end
          end
        end
      RUBY

      File.write(File.join(dir, "app", "settings", "controller.rb"), <<~RUBY)
        module Settings
          class Controller
            def edit
              render("settings/edit", settings_locals)
            end

            def settings_locals
              { active_tab: "site", site_name: Setting.get("site_name") }
            end
          end
        end
      RUBY

      locals = Izen::Native::Analyzer.new(dir).render_locals

      assert_equal %w[ranges revenue chart_labels], locals["admin/dashboard/index"]
      assert_equal %w[active_tab site_name], locals["settings/edit"]
    end
  end

  def test_views_only_overwrite_ivars_whose_locals_are_present
    Dir.mktmpdir("izen-native") do |dir|
      source = scaffold_project(dir)
      out    = File.join(dir, "native")

      Izen::Native::Generator.new(source, out).run

      views = File.read(File.join(out, "generated", "views.rb"))
      assert_includes views, "if locals.key?(", "parent ivars must survive a partial render"
    end
  end

  def test_server_handles_http_edge_cases
    Dir.mktmpdir("izen-server") do |dir|
      source    = scaffold_project(dir)
      routes    = <<~RUBY
        r.get("big") { "a" * 2048 }
        r.get("boom") { raise "boom" }
      RUBY
      routes_rb = File.join(source, "routes.rb")
      File.write(routes_rb, File.read(routes_rb).sub("  # cli:module-routes\n", routes.gsub(/^/, "  ")))

      out = File.join(dir, "native")
      Izen::Native::Generator.new(source, out).run

      asset_url  = JSON.parse(File.read(File.join(out, "public", "assets", "manifest.json")))["application.css"]
      asset_body = File.read(File.join(out, "public", asset_url.delete_prefix("/")))
      log_path   = File.join(dir, "server.log")
      err_path   = File.join(dir, "server.err")

      port = free_port
      env  = {
        "APP_ENV"            => "test",
        "PORT"               => port.to_s,
        "SESSION_SECRET"     => "server-test-secret-" * 4,
        "APP_ENCRYPTION_KEY" => "server-test-key",
        "KAMAL_VERSION"      => "rev-native-1",
        "HEADER_TIMEOUT"     => "1.0",
        "KEEP_ALIVE_TIMEOUT" => "1.0",
        "BODY_TIMEOUT"       => "2.0"
      }
      pid  = Process.spawn(
        env,
        RbConfig.ruby,
        File.join(out, "bin", "serve.rb"),
        chdir: out,
        out:   log_path,
        err:   err_path
      )

      begin
        wait_for_port(port)

        response = http_raw(port, "GET / HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
        assert_equal 200, response[:status]
        assert_includes response[:body], "Hello from Demo"
        assert_equal "close", response[:headers]["connection"]

        # One keep-alive socket: /health must have a single Content-Type even
        # though the helper sets lowercase, a lowercase content-length body
        # must be consumed, and the connection must stay usable afterwards.
        socket = TCPSocket.new("127.0.0.1", port)
        begin
          socket.write("GET /health HTTP/1.1\r\nHost: x\r\n\r\n")
          health = read_http_response(socket)
          assert_equal 200, health[:status]
          assert_includes health[:body], '"revision":"rev-native-1"'
          refute_includes health[:body], '"database"'
          assert_equal "keep-alive", health[:headers]["connection"]
          assert_equal 1, health[:raw_head].downcase.scan(/^content-type:/).length

          socket.write(
            "POST /nope HTTP/1.1\r\nHost: x\r\ncontent-length: 6\r\n" \
            "Content-Type: application/x-www-form-urlencoded\r\n\r\nname=x"
          )
          post = read_http_response(socket)
          assert_includes [ 403, 404 ], post[:status]

          socket.write("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
          again = read_http_response(socket)
          assert_equal 200, again[:status]
          assert_includes again[:body], "Hello from Demo"
        ensure
          socket.close
        end

        assert_equal 400, http_raw(port, "GARBAGE\r\n\r\n")[:status]
        assert_equal 400, http_raw(port, "GET / HTTP/1.1\r\n\r\n")[:status]
        assert_equal 505, http_raw(port, "GET / HTTP/2.0\r\nHost: x\r\n\r\n")[:status]
        assert_equal 501,
          http_raw(port, "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n")[:status]
        assert_equal 413, http_raw(port, "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 999999999\r\n\r\n")[:status]
        assert_equal 431, http_raw(port, "GET / HTTP/1.1\r\nHost: x\r\nX-Big: #{'a' * 20_000}\r\n\r\n")[:status]

        boom = http_raw(port, "GET /boom HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        assert_equal 500, boom[:status]
        assert_includes boom[:body], "Internal Server Error"

        gzipped = http_raw(port, "GET /big HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\nConnection: close\r\n\r\n")
        assert_equal 200, gzipped[:status]
        assert_equal "gzip", gzipped[:headers]["content-encoding"]
        assert_equal "a" * 2048, Zlib.gunzip(gzipped[:body])

        refused = http_raw(
          port,
          "GET /big HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip;q=0\r\nConnection: close\r\n\r\n"
        )
        assert_equal 200, refused[:status]
        assert_nil refused[:headers]["content-encoding"]
        assert_equal "a" * 2048, refused[:body]

        asset = http_raw(port, "GET #{asset_url} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        assert_equal 200, asset[:status]
        assert_equal asset_body, asset[:body]
        assert asset[:headers]["etag"]
        assert_equal "bytes", asset[:headers]["accept-ranges"]

        cached = http_raw(
          port,
          "GET #{asset_url} HTTP/1.1\r\nHost: x\r\n" \
          "If-None-Match: #{asset[:headers]["etag"]}\r\nConnection: close\r\n\r\n"
        )
        assert_equal 304, cached[:status]

        partial = http_raw(
          port,
          "GET #{asset_url} HTTP/1.1\r\nHost: x\r\nRange: bytes=0-4\r\nConnection: close\r\n\r\n"
        )
        assert_equal 206, partial[:status]
        assert_equal "bytes 0-4/#{asset_body.bytesize}", partial[:headers]["content-range"]
        assert_equal asset_body.byteslice(0, 5), partial[:body]

        head_socket = TCPSocket.new("127.0.0.1", port)
        begin
          head_socket.write("HEAD #{asset_url} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
          head = read_http_response(head_socket, body_expected: false)
          assert_equal 200, head[:status]
          assert_equal asset_body.bytesize.to_s, head[:headers]["content-length"]
          assert_equal "", head[:body]
        ensure
          head_socket.close
        end

        gzip_asset = http_raw(
          port,
          "GET #{asset_url} HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\nConnection: close\r\n\r\n"
        )
        assert_equal 200, gzip_asset[:status]
        assert_equal "gzip", gzip_asset[:headers]["content-encoding"]
        assert_includes gzip_asset[:headers]["vary"].to_s, "Accept-Encoding"
        assert_equal asset_body, Zlib.gunzip(gzip_asset[:body])

        slow = TCPSocket.new("127.0.0.1", port)
        begin
          slow.write("GET / HT")
          timed = read_http_response(slow)
          assert_equal 408, timed[:status]
        ensure
          slow.close
        end

        log    = File.read(log_path)
        assert_includes log, "request method=GET path=/health status=200"
        errors = File.read(err_path)
        assert_includes errors, "request error: GET /boom: RuntimeError: boom"
      ensure
        stop_process(pid)
      end
    end
  end

  def test_client_ip_resolves_proxied_addresses
    client_ip = File.expand_path("../../lib/izen/native/runtime/client_ip.rb", __dir__)
    driver    = File.join(Dir.mktmpdir("izen-client-ip"), "driver.rb")
    source    = <<~'RUBY'
      require "CLIENT_IP_PATH"

      def check(label, condition)
        puts("#{condition ? 'ok' : 'FAIL'} #{label}")
        exit 1 unless condition
      end

      check "untrusted peer ignores xff",
        ClientIp.call("REMOTE_ADDR" => "203.0.113.9", "HTTP_X_FORWARDED_FOR" => "198.51.100.1") == "203.0.113.9"
      check "trusted proxy walks xff",
        ClientIp.call("REMOTE_ADDR" => "127.0.0.1", "HTTP_X_FORWARDED_FOR" => "198.51.100.7, 10.0.0.1") == "198.51.100.7"
      check "cloudflare header is ignored",
        ClientIp.call("REMOTE_ADDR" => "127.0.0.1", "HTTP_CF_CONNECTING_IP" => "198.51.100.8") == "127.0.0.1"
      check "trusted private network", ClientIp.trusted?("10.0.0.5") && !ClientIp.trusted?("203.0.113.9")
      puts "ALL OK"
    RUBY
    File.write(driver, source.sub("CLIENT_IP_PATH", client_ip))

    output = IO.popen([ RbConfig.ruby, driver ], err: [ :child, :out ], &:read)
    assert_includes output, "ALL OK", "driver output:\n#{output}"
  end

  private

  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1]
  ensure
    server&.close
  end

  def wait_for_port(port, timeout: 20)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      begin
        TCPSocket.new("127.0.0.1", port).close
        return
      rescue SystemCallError
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          raise "native server did not start on port #{port}"
        end

        sleep 0.05
      end
    end
  end

  def stop_process(pid)
    Process.kill("TERM", pid)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    loop do
      result = Process.waitpid(pid, Process::WNOHANG)
      return if result

      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        Process.kill("KILL", pid)
        Process.waitpid(pid)
        return
      end
      sleep 0.05
    end
  rescue Errno::ESRCH, Errno::ECHILD
    nil
  end

  def http_raw(port, data)
    socket = TCPSocket.new("127.0.0.1", port)
    begin
      socket.write(data)
      read_http_response(socket, body_expected: !data.start_with?("HEAD "))
    ensure
      socket.close
    end
  end

  def read_http_response(socket, timeout: 3, body_expected: true)
    buffer   = "".dup
    deadline = Time.now + timeout
    until buffer.include?("\r\n\r\n")
      remaining = deadline - Time.now
      raise "timed out reading response header" if remaining <= 0
      raise "timed out waiting for response" unless IO.select([ socket ], nil, nil, remaining)

      chunk = socket.read_nonblock(16_384, exception: false)
      if chunk.nil?
        break
      end
      buffer << chunk if chunk.is_a?(String)
    end

    split = buffer.index("\r\n\r\n")
    raise "malformed HTTP response: #{buffer.inspect}" if split.nil?

    raw_head = buffer[0, split]
    body     = buffer[(split + 4), buffer.bytesize - split - 4].to_s
    lines    = raw_head.split("\r\n")
    status   = lines.first.to_s.split(" ")[1].to_i
    headers  = {}
    lines[1..].to_a.each do |line|
      key, value                 = line.split(":", 2)
      headers[key.to_s.downcase] = value.to_s.strip
    end

    length = headers["content-length"].to_i
    if body_expected && status != 304 && status != 204
      while body.bytesize < length
        remaining = deadline - Time.now
        raise "timed out reading response body" if remaining <= 0
        raise "timed out waiting for response body" unless IO.select([ socket ], nil, nil, remaining)

        chunk = socket.read_nonblock(16_384, exception: false)
        break if chunk.nil?

        body << chunk if chunk.is_a?(String)
      end
    end

    { status: status, headers: headers, body: body, raw_head: raw_head }
  end

  # Exercises the runtime Request directly: a multipart form must expose
  # `_csrf`, honour `_method` and keep file parts (the settings-save bug).
  MULTIPART_DRIVER = <<~'RUBY'
    require "REQUEST_PATH"

    boundary = "----TestBoundary123"
    body = [
      "--#{boundary}",
      'Content-Disposition: form-data; name="_csrf"',
      "",
      "tok123",
      "--#{boundary}",
      'Content-Disposition: form-data; name="_method"',
      "",
      "patch",
      "--#{boundary}",
      'Content-Disposition: form-data; name="channels[]"',
      "",
      "qris",
      "--#{boundary}",
      'Content-Disposition: form-data; name="channels[]"',
      "",
      "va",
      "--#{boundary}",
      'Content-Disposition: form-data; name="qris_image"; filename=""',
      "Content-Type: application/octet-stream",
      "",
      "",
      "--#{boundary}",
      'Content-Disposition: form-data; name="site_favicon"; filename="logo.png"',
      "Content-Type: image/png",
      "",
      "PNGDATA",
      "--#{boundary}",
      'Content-Disposition: form-data; name="inline_blob"; filename="blob.bin"',
      "Content-Type: application/octet-stream",
      "",
      "prefix--#{boundary}suffix",
      "--#{boundary}--",
      ""
    ].join("\r\n")

    headers = { "content-type" => "multipart/form-data; boundary=#{boundary}" }
    req     = Request.new("POST", "/admin/settings", "", body, headers)
    params  = req.params
    file    = params["site_favicon"]

    def check(label, condition)
      puts "#{condition ? 'ok' : 'FAIL'} #{label}"
      exit 1 unless condition
    end

    check "csrf",        params["_csrf"] == "tok123"
    check "method param", params["_method"] == "patch"
    check "method swap",  req.request_method == "PATCH"
    check "array",        params["channels"] == %w[qris va]
    check "blank file",   !params.key?("qris_image")
    check "filename",     file.is_a?(Hash) && file[:filename] == "logo.png"
    check "type",         file.is_a?(Hash) && file[:type] == "image/png"
    check "content",      file.is_a?(Hash) && file[:tempfile].read == "PNGDATA"
    inline = params["inline_blob"]
    check "inline boundary", inline.is_a?(Hash) && inline[:tempfile].read == "prefix--#{boundary}suffix"
    puts "ALL OK"
  RUBY

  # A raw-body upload reads `request.content_type` (the full header, like Rack)
  # to pick the MIME it validates and converts; `media_type` drops parameters.
  CONTENT_TYPE_DRIVER = <<~'RUBY'
    require "REQUEST_PATH"

    def check(label, condition)
      puts "#{condition ? 'ok' : 'FAIL'} #{label}"
      exit 1 unless condition
    end

    multipart = Request.new("PUT", "/uploads/proxy/x/y", "", "", { "content-type" => "multipart/form-data; boundary=xyz" })
    json      = Request.new("POST", "/uploads/direct_upload", "", "", { "content-type" => "application/json" })
    blank     = Request.new("GET", "/", "", "", {})

    check "content_type keeps params", multipart.content_type == "multipart/form-data; boundary=xyz"
    check "media_type drops params",  multipart.media_type == "multipart/form-data"
    check "content_type json",         json.content_type == "application/json"
    check "content_type nil",          blank.content_type.nil?
    puts "ALL OK"
  RUBY

  SCHEMA_FRESH_DRIVER = <<~'RUBY'
    # frozen_string_literal: true
    ENV["APP_ENV"] = "test"
    root = ARGV[0]
    Dir.chdir(root)
    require File.join(root, "app.rb")
    Database.migrate!

    def check(label, condition)
      puts "#{condition ? 'ok' : 'FAIL'} #{label}"
      exit 1 unless condition
    end

    check "fresh schema versions", Database.connection.get_first_value("SELECT COUNT(*) FROM schema_migrations").to_i == 3
    check "fresh notes column",    Database.column_exists?("widgets", "notes")
    puts "ALL OK"
  RUBY

  SCHEMA_OLD_DRIVER = <<~'RUBY'
    # frozen_string_literal: true
    ENV["APP_ENV"] = "test"
    root = ARGV[0]
    Dir.chdir(root)
    require File.join(root, "app.rb")
    Database.migrate!

    def check(label, condition)
      puts "#{condition ? 'ok' : 'FAIL'} #{label}"
      exit 1 unless condition
    end

    check "old notes column added", Database.column_exists?("widgets", "notes")
    check "old rows kept",          Database.connection.get_first_value("SELECT COUNT(*) FROM widgets").to_i == 1
    check "old versions recorded",  Database.connection.get_first_value("SELECT COUNT(*) FROM schema_migrations").to_i == 3
    puts "ALL OK"
  RUBY

  # Native migrations: schema.sql cannot ALTER an existing table and the
  # native runtime never runs migrations/*.up.sql. The generated SchemaUpgrades
  # metadata must add the missing column at boot and record the version so a
  # later `izen migration migrate` skips it.
  def test_native_migrate_reconciles_added_columns_and_migration_ledger
    Dir.mktmpdir("izen-native") do |dir|
      source       = scaffold_project(dir)
      versions     = Dir[File.join(source, "migrations", "*.up.sql")].map { |path|
 File.basename(path).split("_").first.to_i }
      next_version = format("%06d", versions.max + 1)
      File.write(
        File.join(source, "migrations", "#{next_version}_add_notes_to_widgets.up.sql"),
        "ALTER TABLE widgets ADD COLUMN notes TEXT;\n"
      )
      out          = File.join(dir, "native")
      Izen::Native::Generator.new(source, out).run

      assert File.file?(File.join(out, "generated", "schema_upgrades.rb"))
      output = run_driver(out, SCHEMA_FRESH_DRIVER)
      assert_includes output, "ALL OK", "fresh driver output:\n#{output}"

      # Simulate a database created before the column migration: migrate only
      # the first two migrations (no ledger), seed a row, then boot the new
      # runtime against it.
      db_path = File.join(out, "storage", "test.db")
      FileUtils.rm_f([ db_path, "#{db_path}-shm", "#{db_path}-wal" ])
      db      = SQLite3::Database.new(db_path)
      versions[0..1].each do |version|
        path = Dir[File.join(source, "migrations", format("%06d", version) + "_*.up.sql")].first
        db.execute_batch(File.read(path))
      end
      db.execute("INSERT INTO widgets (name, price, description) VALUES ('Existing', 1, 'x')")
      db.close

      output = run_driver(out, SCHEMA_OLD_DRIVER)
      assert_includes output, "ALL OK", "existing driver output:\n#{output}"
    end
  end

  def run_driver(out, source = DRIVER)
    driver = File.join(out, "..", "driver.rb")
    File.write(driver, source)
    IO.popen([ RbConfig.ruby, driver, out ], chdir: out, err: [ :child, :out ], &:read)
  end
end
