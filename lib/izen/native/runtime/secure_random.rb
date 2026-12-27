# frozen_string_literal: true

# `SecureRandom` stand-in. Reads /dev/urandom directly so it works under both
# CRuby and Spinel (File I/O is supported) without `require "securerandom"`
# (unsatisfiable under the Spinel require-gate).
module SecureRandom
  HEX = "0123456789abcdef"

  module_function

  def bytes(count)
    File.open("/dev/urandom", "rb") { |io| io.read(count) }
  end

  def hex(count)
    bytes(count).bytes.map { |byte| HEX[byte >> 4] + HEX[byte & 15] }.join
  end

  def urlsafe_base64(count)
    Base64Url.encode(bytes(count))
  end

  # RFC 4122 version-4 UUID in the dashed 8-4-4-4-12 form, built from the same
  # /dev/urandom bytes so app code can use SecureRandom.uuid under Spinel too.
  def uuid
    raw      = bytes(16).bytes
    raw[6]   = (raw[6] & 15) | 64
    raw[8]   = (raw[8] & 63) | 128
    hex      = raw.map { |byte| HEX[byte >> 4] + HEX[byte & 15] }.join
    "#{hex[0, 8]}-#{hex[8, 4]}-#{hex[12, 4]}-#{hex[16, 4]}-#{hex[20, 12]}"
  end
end
