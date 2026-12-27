# frozen_string_literal: true

require_relative "../test_helper"
require "digest"
require "rack/test"

class AssetsTest < Minitest::Test
  def setup
    @root = Dir.mktmpdir("izen-assets")
    FileUtils.mkdir_p(File.join(@root, "assets", "stylesheets"))
    FileUtils.mkdir_p(File.join(@root, "assets", "javascripts"))
    FileUtils.mkdir_p(File.join(@root, "assets", "images"))

    File.write(
      File.join(@root, "assets", "stylesheets", "app.css"),
      ".logo { background: url(\"../images/logo.svg\"); }\n@import \"./base.css\";\n"
    )
    File.write(File.join(@root, "assets", "stylesheets", "base.css"), "body { margin: 0; }\n")
    File.write(File.join(@root, "assets", "images", "logo.svg"), "<svg/>")
    File.write(
      File.join(@root, "assets", "javascripts", "app.js"),
      "import { hi } from \"./greet.js\";\nimport \"./entry.js\";\nconsole.log(hi);\n"
    )
    File.write(File.join(@root, "assets", "javascripts", "greet.js"), "export const hi = \"hi\";\n")
    File.write(File.join(@root, "assets", "javascripts", "entry.js"), "console.log(\"entry\");\n")
  end

  def teardown
    FileUtils.remove_entry(@root) if @root && File.directory?(@root)
  end

  def digest(content)
    Digest::SHA256.hexdigest(content)[0, 8]
  end

  def output_path(manifest, logical)
    File.join(@root, "public", manifest.fetch(logical).delete_prefix("/"))
  end

  def test_builds_fingerprinted_files_and_manifest
    manifest = Izen::Assets.build(root: @root)

    css_url = manifest.fetch("stylesheets/app.css")
    assert_equal "/assets/stylesheets/app-#{digest(File.binread(File.join(@root, 'assets/stylesheets/app.css')))}.css",
      css_url
    assert File.file?(output_path(manifest, "stylesheets/app.css"))
    assert File.file?(output_path(manifest, "images/logo.svg"))
    assert_equal manifest, JSON.parse(File.read(File.join(@root, "public", "assets", "manifest.json")))
    assert_equal css_url, Izen::Assets.path("stylesheets/app.css", root: @root)
  end

  def test_build_is_deterministic_and_removes_stale_output
    manifest = Izen::Assets.build(root: @root)
    File.write(File.join(@root, "public", "assets", "stale.css"), "old")

    assert_equal manifest, Izen::Assets.build(root: @root)
    refute File.exist?(File.join(@root, "public", "assets", "stale.css"))
  end

  def test_rewrites_css_urls_and_imports_to_fingerprinted_targets
    manifest = Izen::Assets.build(root: @root)

    css  = File.read(output_path(manifest, "stylesheets/app.css"))
    logo = manifest.fetch("images/logo.svg")
    base = manifest.fetch("stylesheets/base.css")

    assert_includes css, "url(\"#{logo}\")"
    assert_includes css, "@import \"#{base}\""
  end

  def test_rewrites_relative_js_imports_to_fingerprinted_targets
    manifest = Izen::Assets.build(root: @root)

    js    = File.read(output_path(manifest, "javascripts/app.js"))
    greet = manifest.fetch("javascripts/greet.js")
    entry = manifest.fetch("javascripts/entry.js")

    assert_includes js, "from \"#{greet}\""
    assert_includes js, "import \"#{entry}\""
  end

  def test_leaves_external_absolute_and_data_references_alone
    File.write(
      File.join(@root, "assets", "stylesheets", "external.css"),
      ".a { background: url(https://example.com/a.png); }\n" \
      ".b { background: url(data:image/png;base64,abc); }\n" \
      ".c { background: url(/static/c.png); }\n"
    )
    manifest = Izen::Assets.build(root: @root)
    css      = File.read(output_path(manifest, "stylesheets/external.css"))

    assert_includes css, "url(https://example.com/a.png)"
    assert_includes css, "url(data:image/png;base64,abc)"
    assert_includes css, "url(/static/c.png)"
  end

  def test_missing_manifest_and_missing_asset_raise
    assert_raises(Izen::Assets::MissingAsset) { Izen::Assets.path("application.css", root: @root) }

    Izen::Assets.build(root: @root)
    error = assert_raises(Izen::Assets::MissingAsset) { Izen::Assets.path("missing.css", root: @root) }
    assert_includes error.message, "izen assets build"
  end

  def test_missing_source_directory_is_a_no_op
    empty = Dir.mktmpdir("izen-assets-empty")
    begin
      assert_equal({}, Izen::Assets.build(root: empty))
      refute File.exist?(File.join(empty, "public"))
    ensure
      FileUtils.remove_entry(empty)
    end
  end

  def test_cli_assets_build
    previous  = Izen.root
    Izen.root = @root
    output,   = capture_io { Izen::Cli.run([ "assets", "build" ]) }

    assert_includes output, "public/assets/stylesheets/app-"
    assert File.file?(File.join(@root, "public", "assets", "manifest.json"))
  ensure
    Izen.root = previous
  end
end

class AssetsApplicationTest < Minitest::Test
  class App < Izen::Application
    route do |r|
      r.get("asset-url") { asset_path("application.css") }
      r.root { "root" }
    end
  end

  include Rack::Test::Methods

  def app
    App
  end

  def setup
    @assets = File.join(Izen.root, "assets")
    @public = File.join(Izen.root, "public")
    FileUtils.mkdir_p(@assets)
    File.write(File.join(@assets, "application.css"), "body { color: black; }\n")
    Izen::Assets.build
  end

  def teardown
    FileUtils.rm_rf(@assets)
    FileUtils.rm_rf(File.join(@public, "assets"))
    FileUtils.rm_f(File.join(@public, "probe.txt"))
    Dir.rmdir(@public) if File.directory?(@public) && Dir.empty?(@public)
  end

  def test_asset_path_reads_the_manifest_and_public_files_are_served
    get "/asset-url"

    assert last_response.ok?
    url = last_response.body
    assert_match %r{\A/assets/application-[0-9a-f]{8}\.css\z}, url

    get url
    assert_equal 200, last_response.status
    assert_includes last_response.content_type, "text/css"
    assert_equal "body { color: black; }\n", last_response.body
  end

  def test_serves_other_public_files_and_falls_through_missing_ones
    File.write(File.join(@public, "probe.txt"), "probe")

    get "/probe.txt"
    assert_equal 200, last_response.status
    assert_equal "probe", last_response.body

    get "/probe-missing.txt"
    assert_equal 404, last_response.status
  end
end
