# frozen_string_literal: true

module Izen
  # Arithmetic form challenge. Mirrors Izen::Challenge on CRuby: only a nonce,
  # a keyed answer hash and the issue time go into the signed session cookie.
  module Challenge
    MIN_ELAPSED = 2
    MAX_AGE     = 7200
    OPERATORS   = %w[+ - * /].freeze
    SYMBOLS     = { "+" => "+", "-" => "−", "*" => "×", "/" => "÷" }.freeze

    module_function

    def generate(now: Time.now)
      operator    = OPERATORS[rand(OPERATORS.length)]
      left, right = operands(operator)
      nonce       = SecureRandom.hex(16)
      {
        "left"        => left,
        "right"       => right,
        "operator"    => operator,
        "nonce"       => nonce,
        "answer_hash" => hash_answer(nonce, answer_for(operator, left, right).to_s),
        "issued_at"   => now.to_i
      }
    end

    def session_payload(challenge)
      return nil unless challenge.is_a?(Hash)

      {
        "nonce"       => challenge["nonce"].to_s,
        "answer_hash" => challenge["answer_hash"].to_s,
        "issued_at"   => challenge["issued_at"]
      }
    end

    def nonce(challenge)
      return "" unless challenge.is_a?(Hash)

      challenge["nonce"].to_s
    end

    def hash_answer(nonce, answer)
      Izen::HMAC.hex("challenge:v1:#{nonce}:#{answer}")
    end

    def question(challenge)
      operator = challenge["operator"] || "+"
      "#{challenge["left"]} #{SYMBOLS.fetch(operator, "+")} #{challenge["right"]}"
    end

    def verify(challenge, given, now: Time.now)
      return :missing unless challenge.is_a?(Hash)

      answer   = given.to_s.strip
      expected = challenge["answer_hash"].to_s
      nonce    = challenge["nonce"].to_s
      return :missing if answer.empty? || expected.empty? || nonce.empty?

      elapsed = now.to_i - challenge["issued_at"].to_i
      return :too_fast if elapsed < MIN_ELAPSED
      return :expired if elapsed > MAX_AGE
      return :wrong unless answer.match?(/\A\d{1,3}\z/)

      actual = hash_answer(nonce, answer.to_i.to_s)
      Rack::Utils.secure_compare(actual, expected) ? nil : :wrong
    end

    def operands(operator)
      case operator
      when "-"
        right = 2 + rand(8)
        [ right + 1 + rand(9), right ]
      when "*"
        [ 2 + rand(8), 2 + rand(8) ]
      when "/"
        divisor = 2 + rand(4)
        [ divisor * (2 + rand(8)), divisor ]
      else
        [ 2 + rand(8), 2 + rand(8) ]
      end
    end

    def answer_for(operator, left, right)
      case operator
      when "-" then left - right
      when "*" then left * right
      when "/" then left / right
      else left + right
      end
    end
  end
end
