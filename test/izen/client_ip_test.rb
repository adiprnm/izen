# frozen_string_literal: true

require_relative "../test_helper"

class ClientIPTest < Minitest::Test
  def setup
    @previous_trusted = ENV["TRUSTED_PROXIES"]
    ENV.delete("TRUSTED_PROXIES")
    Izen::ClientIP.reset!
  end

  def teardown
    if @previous_trusted.nil?
      ENV.delete("TRUSTED_PROXIES")
    else
      ENV["TRUSTED_PROXIES"] = @previous_trusted
    end
    Izen::ClientIP.reset!
  end

  def test_untrusted_peer_ignores_forwarded_headers
    env = {
      "REMOTE_ADDR"           => "198.51.100.20",
      "HTTP_X_FORWARDED_FOR"  => "203.0.113.9",
      "HTTP_CF_CONNECTING_IP" => "203.0.113.10"
    }

    assert_equal "198.51.100.20", Izen::ClientIP.call(env)
  end

  def test_trusted_peer_walks_forwarded_for_from_the_right
    env = {
      "REMOTE_ADDR"          => "10.0.0.5",
      "HTTP_X_FORWARDED_FOR" => "192.0.2.1, 203.0.113.9, 10.0.0.7"
    }

    assert_equal "203.0.113.9", Izen::ClientIP.call(env)
  end

  def test_forged_leftmost_forwarded_address_is_not_used
    env = {
      "REMOTE_ADDR"          => "127.0.0.1",
      "HTTP_X_FORWARDED_FOR" => "1.2.3.4, 203.0.113.9"
    }

    assert_equal "203.0.113.9", Izen::ClientIP.call(env)
  end

  def test_cloudflare_proxy_hops_are_skipped
    env = {
      "REMOTE_ADDR"           => "10.0.0.5",
      "HTTP_X_FORWARDED_FOR"  => "203.0.113.9, 173.245.48.10",
      "HTTP_CF_CONNECTING_IP" => "203.0.113.99"
    }

    assert_equal "203.0.113.9", Izen::ClientIP.call(env)
  end

  def test_cf_connecting_ip_is_never_trusted
    env = {
      "REMOTE_ADDR"           => "127.0.0.1",
      "HTTP_X_FORWARDED_FOR"  => "203.0.113.9",
      "HTTP_CF_CONNECTING_IP" => "203.0.113.99"
    }

    assert_equal "203.0.113.9", Izen::ClientIP.resolve(env)
  end

  def test_all_proxies_in_chain_returns_the_leftmost
    env = {
      "REMOTE_ADDR"          => "127.0.0.1",
      "HTTP_X_FORWARDED_FOR" => "10.0.0.1, 192.168.1.2"
    }

    assert_equal "10.0.0.1", Izen::ClientIP.call(env)
  end

  def test_ipv6_loopback_and_bracketed_forwarded_entry
    env = {
      "REMOTE_ADDR"          => "[::1]:4000",
      "HTTP_X_FORWARDED_FOR" => "[2001:db8::9]:1234"
    }

    assert_equal "2001:db8::9", Izen::ClientIP.call(env)
  end

  def test_extra_trusted_proxies_from_environment
    ENV["TRUSTED_PROXIES"] = "203.0.113.0/24"
    Izen::ClientIP.reset!
    env                    = {
      "REMOTE_ADDR"          => "203.0.113.5",
      "HTTP_X_FORWARDED_FOR" => "198.51.100.7"
    }

    assert_equal "198.51.100.7", Izen::ClientIP.call(env)
  end

  def test_missing_peer_falls_back_to_loopback_and_uses_forwarded_for
    env = { "HTTP_X_FORWARDED_FOR" => "203.0.113.9" }

    assert_equal "203.0.113.9", Izen::ClientIP.call(env)
    assert_equal "127.0.0.1", Izen::ClientIP.call({})
  end

  def test_parses_the_standard_forwarded_header
    env = { "REMOTE_ADDR" => "10.0.0.1", "HTTP_FORWARDED" => "for=203.0.113.9;proto=https, for=10.0.0.1" }

    assert_equal "203.0.113.9", Izen::ClientIP.call(env)
  end

  def test_trusted_handles_invalid_addresses
    refute Izen::ClientIP.trusted?("not-an-ip")
    assert Izen::ClientIP.trusted?("127.0.0.1")
  end
end
