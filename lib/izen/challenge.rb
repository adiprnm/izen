# frozen_string_literal: true

require "securerandom"

module Izen
  # Arithmetic question that stops naive form bots on public forms.
  #
  # The question is generated on the server on every render. Only a nonce, a
  # keyed hash of the answer and the issue time belong in the signed session
  # cookie — never the operands or the plaintext answer. The session cookie is
  # signed, not encrypted, so a determinable plaintext answer would be readable.
  #
  #   state = Izen::Challenge.generate
  #   session["challenge"] = Izen::Challenge.session_payload(state)
  #   # render the question from +state+, then on submit:
  #   Izen::Challenge.verify(session["challenge"], params["answer"])
  #
  # #verify returns nil when the answer is accepted, otherwise :missing,
  # :too_fast, :expired or :wrong.
  module Challenge
    # A person needs a moment to read the question and type an answer; a script
    # posts in milliseconds.
    MIN_ELAPSED = 2

    # A tab left open overnight must not stay submittable.
    MAX_AGE = 7200

    # Every operation is drawn, so a bot cannot assume the answer is a sum.
    OPERATORS = %w[+ - * /].freeze

    # What the visitor reads. The answer stays an integer, so the form never has
    # to parse these symbols back.
    SYMBOLS = { "+" => "+", "-" => "−", "*" => "×", "/" => "÷" }.freeze

    module_function

    # Small numbers only: each answer stays a positive integer of one or two
    # digits. `rand(n)` with an integer argument also keeps the native
    # (Spinel) build happy.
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

    # The minimal safe part of a generated challenge to persist in the session:
    # no operands, no plaintext answer.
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

    # Subtraction always stays above zero, multiplication stays within two
    # digits, and division is built from a product so the answer is whole.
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
