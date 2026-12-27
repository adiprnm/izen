# frozen_string_literal: true

require "ipaddr"

# Resolves the real client IP behind a reverse proxy (Kamal's proxy,
# Cloudflare, an ingress). Native mirror of Izen::ClientIP:
#
#   1. `CF-Connecting-IP` when Cloudflare is trusted (`TRUST_CLOUDFLARE=1`) or
#      the peer is in the trusted-proxy ranges;
#   2. the rightmost non-trusted address in `X-Forwarded-For` when the peer is
#      a trusted proxy;
#   3. the peer address.
#
# Trusted proxies default to loopback and the private ranges, so a directly
# reachable app ignores a forged `X-Forwarded-For`. Override or extend them
# with the comma-separated `TRUSTED_PROXIES` env var (CIDRs).
module ClientIp
  CLOUDFLARE_HEADER = "HTTP_CF_CONNECTING_IP"

  DEFAULT_TRUSTED_PROXIES = %w[
    127.0.0.0/8
    ::1/128
    10.0.0.0/8
    172.16.0.0/12
    192.168.0.0/16
    fc00::/7
  ].freeze

  module_function

  def trusted_proxies
    @trusted_proxies ||= parse_proxies(ENV["TRUSTED_PROXIES"]) ||
                         DEFAULT_TRUSTED_PROXIES.map { |cidr| IPAddr.new(cidr) }
  end

  def trust_cloudflare?
    return @trust_cloudflare unless @trust_cloudflare.nil?

    ENV["TRUST_CLOUDFLARE"] == "1"
  end

  def call(env)
    peer = presence(env["REMOTE_ADDR"]).to_s

    if (trust_cloudflare? || trusted?(peer)) && (cloudflare = presence(env[CLOUDFLARE_HEADER]))
      return cloudflare
    end

    return peer unless trusted?(peer)

    forwarded = forwarded_for(env)
    forwarded.reverse_each { |ip| return ip unless trusted?(ip) }
    peer
  end

  def trusted?(ip)
    address = IPAddr.new(ip.to_s)
    trusted_proxies.any? { |network| network.include?(address) }
  rescue StandardError
    false
  end

  def parse_proxies(value)
    return nil if value.to_s.strip.empty?

    value.split(",").map { |cidr| IPAddr.new(cidr.strip) }
  rescue StandardError
    nil
  end

  def presence(value)
    value.to_s.strip.empty? ? nil : value.to_s.strip
  end

  def forwarded_for(env)
    list = []
    env["HTTP_X_FORWARDED_FOR"].to_s.split(",").each do |entry|
      ip = entry.to_s.strip
      list << ip unless ip.empty?
    end
    list
  end
end
