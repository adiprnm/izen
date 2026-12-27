# frozen_string_literal: true

module Izen
  # Resolves the visitor IP through a trusted reverse-proxy chain:
  # Cloudflare -> kamal-proxy -> app. X-Forwarded-For is walked from the right,
  # skipping loopback, private and Cloudflare ranges plus any extra CIDRs in
  # TRUSTED_PROXIES. CF-Connecting-IP is never trusted: a caller that reaches the
  # origin directly can set it to anything, while the rightmost XFF entry is
  # written by a trusted hop.
  module ClientIP
    DEFAULT_TRUSTED_CIDRS = [
      "127.0.0.0/8",
      "::1/128",
      "10.0.0.0/8",
      "172.16.0.0/12",
      "192.168.0.0/16",
      "fc00::/7",
      "fe80::/10",
      # Cloudflare IPv4.
      "173.245.48.0/20",
      "103.21.244.0/22",
      "103.22.200.0/22",
      "103.31.4.0/22",
      "141.101.64.0/18",
      "108.162.192.0/18",
      "190.93.240.0/20",
      "188.114.96.0/20",
      "197.234.240.0/22",
      "198.41.128.0/17",
      "162.158.0.0/15",
      "104.16.0.0/13",
      "104.24.0.0/14",
      "172.64.0.0/13",
      "131.0.72.0/22",
      # Cloudflare IPv6.
      "2400:cb00::/32",
      "2606:4700::/32",
      "2803:f800::/32",
      "2405:b500::/32",
      "2405:8100::/32",
      "2a06:98c0::/29",
      "2c0f:f248::/32"
    ].freeze

    module_function

    # Accepts a Rack env hash (the caller passes request.env).
    def call(env)
      resolve(env)
    end

    def resolve(env)
      unless env.is_a?(Hash)
        return ""
      end

      peer = normalize_ip(env["REMOTE_ADDR"].to_s)
      # The native runtime has no socket peer exposed; treat the local server as
      # the trusted hop so X-Forwarded-For still resolves behind kamal-proxy.
      peer = "127.0.0.1" if peer.empty?

      unless trusted?(peer)
        return peer
      end

      forwarded = forwarded_for(env)
      index     = forwarded.length - 1
      while index >= 0
        candidate = forwarded[index]
        return candidate unless trusted?(candidate)
        index    -= 1
      end
      return forwarded.first if forwarded.length > 0
      peer
    end

    def forwarded_for(env)
      raw = env["HTTP_X_FORWARDED_FOR"].to_s
      raw = forwarded_header(env) if raw.strip.empty?
      return [] if raw.strip.empty?

      out = []
      raw.split(",").each do |part|
        value = normalize_ip(part.to_s)
        next if value.empty? || value.downcase == "unknown"
        out << value
      end
      out
    end

    # Standard Forwarded header fallback: for=<client>, for=<proxy>.
    def forwarded_header(env)
      raw = env["HTTP_FORWARDED"].to_s
      return "" if raw.strip.empty?

      values = []
      raw.split(",").each do |entry|
        value = ""
        entry.split(";").each do |part|
          pair  = part.strip
          next unless pair.downcase.start_with?("for=")
          value = pair[4, pair.length].to_s
          break
        end
        if value.start_with?('"') && value.end_with?('"') && value.length >= 2
          value = value[1, value.length - 2]
        end
        values << value unless value.empty?
      end
      values.join(",")
    end

    def normalize_ip(value)
      text = value.to_s.strip
      return "" if text.empty?

      if text.start_with?("[")
        close = text.index("]")
        return text[1, close - 1] if close
        return ""
      end

      # IPv4 with :port (single colon, dotted quad).
      if text.include?(".") && text.split(":").length == 2
        text = text.split(":", 2).first.to_s
      elsif !text.include?(".") && text.include?(":") && text.split(":").length == 2
        # hostname:port is not an IP; leave it to parse_ip (returns nil).
        text = text
      end

      if text.include?("%")
        text = text.split("%", 2).first.to_s
      end
      text
    end

    def trusted?(value)
      parsed          = parse_ip(value)
      return false unless parsed
      family, address = parsed
      trusted_networks.each do |network|
        family_cidr, base, prefix = network
        next unless family_cidr == family
        bits  = family == 4 ? 32 : 128
        shift = bits - prefix
        return true if (address >> shift) == (base >> shift)
      end
      false
    end

    def trusted_networks
      extra = ENV["TRUSTED_PROXIES"].to_s.strip
      if @trusted_networks && @trusted_env == extra
        return @trusted_networks
      end

      raw = DEFAULT_TRUSTED_CIDRS.dup
      extra.split(",").each do |part|
        cidr = part.to_s.strip
        raw << cidr unless cidr.empty?
      end
      networks = []
      raw.each do |cidr|
        parsed = parse_cidr(cidr)
        networks << parsed if parsed
      end
      @trusted_env      = extra
      @trusted_networks = networks
    end

    def reset!
      @trusted_env      = nil
      @trusted_networks = nil
    end

    def parse_cidr(cidr)
      parts        = cidr.to_s.strip.split("/", 2)
      parsed       = parse_ip(parts[0].to_s)
      return nil unless parsed
      family, base = parsed
      bits         = family == 4 ? 32 : 128
      prefix       = parts.length == 2 ? parts[1].to_i : bits
      return nil if prefix < 0 || prefix > bits
      [ family, base, prefix ]
    end

    # Returns [4|6, integer address] or nil.
    def parse_ip(value)
      text = value.to_s.strip
      return nil if text.empty?
      if text.include?(".")
        parse_ipv4(text)
      else
        parse_ipv6(text)
      end
    end

    def parse_ipv4(text)
      parts = text.split(".", -1)
      return nil unless parts.length == 4
      value = 0
      parts.each do |part|
        return nil unless part.match?(/\A\d{1,3}\z/)
        octet = part.to_i
        return nil if octet > 255
        value = (value << 8) | octet
      end
      [ 4, value ]
    end

    def parse_ipv6(text)
      return nil unless text.include?(":")
      halves = text.split("::", -1)
      return nil if halves.length > 2

      head   = halves[0].to_s.empty? ? [] : halves[0].split(":")
      tail   = halves.length == 2 ? (halves[1].to_s.empty? ? [] : halves[1].split(":")) : []
      groups = head + tail
      return nil if groups.length > 8
      if halves.length == 2
        missing = 8 - groups.length
        return nil if missing < 1
        middle  = Array.new(missing, "0")
        head    = head + middle
      else
        return nil unless groups.length == 8
        head = groups
      end
      value = 0
      head.each do |group|
        return nil unless group.match?(/\A[0-9a-fA-F]{1,4}\z/)
        value = (value << 16) | group.to_i(16)
      end
      [ 6, value ]
    end
  end
end
