# frozen_string_literal: true

require_relative "../../test_helper"
require "rack/test"

class ControllerTest < Minitest::Test
  # Calls an app helper with a keyword argument through Base::Controller's
  # method_missing. Before keyword forwarding was fixed this raised
  # ArgumentError (a positional Hash reached a keyword-only method).
  class KwargsController < Izen::Base::Controller
    def call
      app_helper(preserve: [ "cart" ])
    end
  end

  class HelperController < Izen::Base::Controller
    def call
      [ csrf_token.length, presence("  y  "), parse_datetime("2026-01-02").to_s ].join("/")
    end
  end

  class App < Izen::Application
    def app_helper(preserve:)
      preserve.join(",")
    end

    route do |r|
      r.root { KwargsController.new(self).call }
      r.get("helpers") { HelperController.new(self).call }
    end
  end

  include Rack::Test::Methods

  def app
    App
  end

  def test_method_missing_forwards_keyword_arguments
    get "/"

    assert last_response.ok?
    assert_equal "cart", last_response.body
  end

  def test_controllers_reach_the_generic_helpers
    get "/helpers"

    assert last_response.ok?
    assert_equal "64/y/#{Time.utc(2026, 1, 2)}", last_response.body
  end
end
