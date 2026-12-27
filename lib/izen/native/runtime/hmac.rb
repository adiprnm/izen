# frozen_string_literal: true

module Izen
  # Hex HMAC-SHA256 keyed by the session secret. Mirrors Izen::HMAC on CRuby;
  # the key resolution matches SessionCodec so both codecs share one secret.
  module HMAC
    module_function

    def hex(data)
      Crypto.hmac_sha256_hex(SessionCodec.secret, data.to_s)
    end
  end
end
