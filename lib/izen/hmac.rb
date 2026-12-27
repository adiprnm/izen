# frozen_string_literal: true

module Izen
  # Hex HMAC-SHA256 keyed by the application's session secret, so values
  # derived from it (challenge answers, visitor hashes) are bound to this
  # deployment without exposing the secret in the signed session cookie.
  # Built on Izen::Base::Session#hmac (Digest, not OpenSSL); the native runtime
  # mirrors it over Izen::Crypto.
  module HMAC
    module_function

    def hex(data)
      Izen::Base::Session.hmac(data.to_s).unpack1("H*")
    end
  end
end
