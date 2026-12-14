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
# (text/event-stream) must pass through untouched.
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

  # Returns the body to write: gzipped when the client accepts it and the
  # payload is worth compressing, the original bytes otherwise. Sets
  # Content-Encoding on the response when it compresses, and Vary on any
  # compressible response so caches keep the two encodings apart.
  def encode(response, body, accept_encoding)
    return body unless compressible?(response)
    return body if body.bytesize < MIN_BYTES

    add_vary(response)
    return body unless accept_encoding.to_s.downcase.include?("gzip")

    packed = Zlib.gzip(body, level: 1)
    # Only pay the header for a body that actually got smaller.
    return body if packed.bytesize >= body.bytesize

    response["Content-Encoding"] = "gzip"
    packed
  end

  def compressible?(response)
    return false if response.headers["Content-Encoding"]
    return false unless response.status == 200

    TYPES.include?(media_type(response.headers["Content-Type"]))
  end

  # The bare type, without parameters: "text/html; charset=utf-8" ->
  # "text/html". write_response defaults a missing Content-Type to text/html.
  def media_type(content_type)
    value = content_type.to_s
    return "text/html" if value.empty?

    value.split(";")[0].to_s.strip.downcase
  end

  def add_vary(response)
    vary = response.headers["Vary"].to_s
    return if vary.downcase.include?("accept-encoding")

    response["Vary"] = vary.empty? ? "Accept-Encoding" : "#{vary}, Accept-Encoding"
  end
end
