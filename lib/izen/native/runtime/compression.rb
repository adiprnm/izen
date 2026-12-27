# frozen_string_literal: true

require "zlib"

# gzip for text responses.
#
# The origin's egress is capped (~20 Mbps) and the homepage leaves here as
# ~34 KB of uncompressed HTML, which pins the origin at ~70 rps; gzipped it is
# ~8 KB, i.e. 4-5x the requests per second for the same bytes. Mirrors the
# Rack::Deflater setup in the CRuby build's config.ru so both builds answer
# the same: the same content types, a 1 KB floor, and Vary: Accept-Encoding.
#
# The include list is explicit on purpose: images, fonts and the SSE stream
# (text/event-stream) must pass through untouched. Static files are compressed
# ahead of time (see Assets.build / StaticFile), so they are not re-gzipped
# per request here.
module Compression
  MIN_BYTES = 1024

  TYPES = %w[
    text/html
    text/css
    text/plain
    text/javascript
    application/javascript
    application/json
    application/xml
    image/svg+xml
  ].freeze

  module_function

  # Parses Accept-Encoding (q-values included): gzip is acceptable when its
  # q > 0, or via `*` when gzip is not named. `gzip;q=0` is a refusal.
  def accepts_gzip?(header_value)
    text = header_value.to_s
    return false if text.empty?

    gzip_q = nil
    star_q = nil
    text.split(",").each do |entry|
      parts  = entry.split(";")
      coding = parts[0].to_s.strip.downcase
      q      = 1.0
      index  = 1
      while index < parts.length
        param  = parts[index].to_s.strip.downcase
        if param.start_with?("q=")
          q = param[2, param.length].to_f
        end
        index += 1
      end
      if coding == "gzip" || coding == "x-gzip"
        gzip_q = q
      elsif coding == "*"
        star_q = q
      end
    end

    return !star_q.nil? && star_q > 0.0 if gzip_q.nil?

    gzip_q > 0.0
  end

  # Returns the body to write: gzipped when the client accepts it and the
  # payload is worth compressing, the original bytes otherwise. Sets
  # Content-Encoding on the response when it compresses, and Vary on any
  # compressible response so caches keep the two encodings apart.
  def encode(response, body, accept_encoding)
    return body unless compressible?(response)
    return body if body.bytesize < MIN_BYTES

    add_vary(response)
    return body unless accepts_gzip?(accept_encoding)

    packed = Zlib.gzip(body, level: 1)
    # Only pay the header for a body that actually got smaller.
    return body if packed.bytesize >= body.bytesize

    set_header(response, "Content-Encoding", "gzip")
    packed
  end

  def compressible?(response)
    return false if header_value(response, "Content-Encoding")

    status = response.status.to_i
    return false if status < 200 || status >= 300

    TYPES.include?(media_type(header_value(response, "Content-Type")))
  end

  # The bare type, without parameters: "text/html; charset=utf-8" ->
  # "text/html". A missing Content-Type defaults to text/html, matching the
  # server's default response header.
  def media_type(content_type)
    value = content_type.to_s
    return "text/html" if value.empty?

    value.split(";")[0].to_s.strip.downcase
  end

  def add_vary(response)
    vary = header_value(response, "Vary").to_s
    return if vary.downcase.include?("accept-encoding")

    value = vary.empty? ? "Accept-Encoding" : "#{vary}, Accept-Encoding"
    set_header(response, "Vary", value)
  end

  # Header names are case-insensitive; app helpers and controllers sometimes
  # set "content-type" while Roda code sets "Content-Type".
  def header_value(response, name)
    target = name.to_s.downcase
    response.headers.each do |key, value|
      return value.to_s if key.to_s.downcase == target
    end
    nil
  end

  def set_header(response, name, value)
    target                                            = name.to_s.downcase
    existing_key                                      = nil
    response.headers.each { |key, _item| existing_key = key if key.to_s.downcase == target }
    if existing_key.nil?
      response[name] = value
    else
      response.headers[existing_key] = value
    end
  end
end
