# frozen_string_literal: true

require_relative "../test_helper"
require "openssl"

class HmacTest < Minitest::Test
  def test_matches_openssl_hmac_sha256_with_the_session_secret
    expected = OpenSSL::HMAC.hexdigest("SHA256", Izen::Base::Session.secret, "payload")

    assert_equal expected, Izen::HMAC.hex("payload")
  end

  def test_is_deterministic_and_data_sensitive
    first = Izen::HMAC.hex("payload")

    assert_equal first, Izen::HMAC.hex("payload")
    refute_equal first, Izen::HMAC.hex("other")
    assert_match(/\A[0-9a-f]{64}\z/, first)
  end
end
