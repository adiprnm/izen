# frozen_string_literal: true

require_relative "../test_helper"
require "rack/test"

class StaticTest < Minitest::Test
  include Rack::Test::Methods

  FALLBACK = ->(_env) { [ 404, { "content-type" => "text/plain" }, [ "missing" ] ] }

  def setup
    @root = Dir.mktmpdir("izen-static")
    write("vendor/lexxy/highlight.mjs", "export {}")
    write("assets/application.css", "body {}")
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def app
    Izen::Static.new(FALLBACK, root: @root, url_prefix: "/")
  end

  def test_serves_files_from_the_root
    get "/assets/application.css"

    assert_equal 200, last_response.status
    assert_equal "body {}", last_response.body
  end

  def test_vendor_assets_carry_a_noindex_header
    get "/vendor/lexxy/highlight.mjs"

    assert_equal 200, last_response.status
    assert_equal "noindex", last_response.headers["x-robots-tag"]
  end

  def test_other_static_files_do_not_carry_the_header
    get "/assets/application.css"

    assert_nil last_response.headers["x-robots-tag"]
  end

  def test_missing_files_fall_through_without_the_header
    get "/vendor/missing.js"

    assert_equal 404, last_response.status
    assert_nil last_response.headers["x-robots-tag"]
  end

  private

  def write(relative, content)
    path = File.join(@root, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end
end
