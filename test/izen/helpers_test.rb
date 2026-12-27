# frozen_string_literal: true

require_relative "../test_helper"
require "rack/test"

class HelpersTest < Minitest::Test
  class App < Izen::Application
    def logger
      @logger ||= Logger.new(File::NULL)
    end

    def csrf_exempt?(path)
      path == "/webhook"
    end

    route do |r|
      verify_csrf!(r)

      r.get("safe") { "safe" }
      r.get("token") { csrf_token }
      r.get("field") { csrf_field }
      r.get("meta") { csrf_meta_tag }
      r.get("capture") { capture { @_out_buf << "captured" } }
      r.get("presence") { presence("  x  ").to_s }
      r.get("simple_format") { simple_format("a\n\nb") }
      r.get("parse_datetime") { parse_datetime("2026-01-02 03:04:05").to_s }
      r.get("bad_datetime") { parse_datetime("not a date").to_s }
      r.get("request_host") { request_host }
      r.get("absolute") { absolute_url("/x") }
      r.get("canonical") { canonical_url }
      r.get("css") { safe_custom_css("a{}</style><script>") }
      r.post("csrf") { "ok" }
      r.post("webhook") { "hooked" }
      r.post("form") do
        form_tag("/csrf", method: :delete) { @_out_buf << "body" }
      end
    end
  end

  include Rack::Test::Methods

  def app
    App
  end

  def token
    get "/token"
    last_response.body
  end

  def test_safe_methods_pass_without_a_token
    get "/safe"

    assert_equal 200, last_response.status
    assert_equal "safe", last_response.body
  end

  def test_token_helpers_share_one_session_token
    first = token
    get "/field"
    field = last_response.body
    get "/meta"
    meta  = last_response.body

    assert_match(/\A[0-9a-f]{64}\z/, first)
    assert_includes field, %(name="_csrf" value="#{first}")
    assert_includes meta, %(name="csrf-token" content="#{first}")
  end

  def test_missing_and_wrong_tokens_are_rejected
    post "/csrf"

    assert_equal 403, last_response.status
    assert_equal "Invalid CSRF token", last_response.body

    post "/csrf", { "_csrf" => "nope" }

    assert_equal 403, last_response.status
  end

  def test_field_and_header_tokens_are_accepted
    value = token
    post "/csrf", { "_csrf" => value }

    assert_equal 200, last_response.status
    assert_equal "ok", last_response.body

    post "/csrf", {}, { "HTTP_X_CSRF_TOKEN" => value }

    assert_equal 200, last_response.status
  end

  def test_truncated_multipart_body_is_a_bad_request
    post "/csrf", "------test\r\n", "CONTENT_TYPE" => "multipart/form-data; boundary=----test"

    assert_equal 400, last_response.status
    assert_equal "Bad request", last_response.body
  end

  def test_exempt_path_skips_the_token_check
    post "/webhook"

    assert_equal 200, last_response.status
    assert_equal "hooked", last_response.body
  end

  def test_form_tag_renders_csrf_and_method_override
    value = token
    post "/form", { "_csrf" => value }

    assert_equal 200, last_response.status
    assert_includes last_response.body, %(<form action="/csrf" method="post">)
    assert_includes last_response.body, %(name="_csrf" value="#{value}")
    assert_includes last_response.body, %(name="_method" value="delete")
    assert_includes last_response.body, "body"
  end

  def test_capture_returns_the_block_output
    get "/capture"

    assert_equal "captured", last_response.body
  end

  def test_formatting_helpers
    get "/presence"
    assert_equal "x", last_response.body

    get "/simple_format"
    assert_equal "<p>a</p><p>b</p>", last_response.body

    get "/parse_datetime"
    assert_equal Time.utc(2026, 1, 2, 3, 4, 5).to_s, last_response.body

    get "/bad_datetime"
    assert_equal "", last_response.body

    get "/css"
    refute_includes last_response.body, "</style>"
  end

  def test_url_helpers
    get "/request_host"
    assert_equal "example.org", last_response.body

    previous       = ENV["APP_URL"]
    ENV["APP_URL"] = "https://example.test"
    get "/absolute"
    assert_equal "https://example.test/x", last_response.body
    get "/canonical"
    assert_equal "https://example.test/canonical", last_response.body
  ensure
    ENV["APP_URL"] = previous
  end
end
