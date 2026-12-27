# frozen_string_literal: true

require_relative "../test_helper"

class ChallengeTest < Minitest::Test
  def setup
    @now       = Time.now
    @challenge = Izen::Challenge.generate(now: @now)
  end

  def test_generate_keeps_the_answer_out_of_the_hash
    assert_includes %w[+ - * /], @challenge["operator"]
    assert_match(/\A[0-9a-f]{32}\z/, @challenge["nonce"])
    assert_match(/\A[0-9a-f]{64}\z/, @challenge["answer_hash"])
    assert_nil @challenge["answer"]
  end

  def test_session_payload_drops_the_operands
    payload = Izen::Challenge.session_payload(@challenge)

    assert_equal %w[answer_hash issued_at nonce], payload.keys.sort
    assert_nil payload["left"]
    assert_equal @challenge["nonce"], Izen::Challenge.nonce(payload)
  end

  def test_verify_accepts_the_correct_answer_after_the_minimum_delay
    answer = Izen::Challenge.answer_for(
      @challenge["operator"], @challenge["left"], @challenge["right"]
    )

    assert_nil Izen::Challenge.verify(@challenge, answer.to_s, now: @now + 2)
  end

  def test_verify_rejects_too_fast_expired_wrong_and_missing
    answer = Izen::Challenge.answer_for(
      @challenge["operator"], @challenge["left"], @challenge["right"]
    )

    assert_equal :too_fast, Izen::Challenge.verify(@challenge, answer.to_s, now: @now + 1)
    assert_equal :expired, Izen::Challenge.verify(@challenge, answer.to_s, now: @now + 7201)
    assert_equal :wrong, Izen::Challenge.verify(@challenge, (answer + 1).to_s, now: @now + 2)
    assert_equal :missing, Izen::Challenge.verify(nil, answer.to_s, now: @now + 2)
    assert_equal :missing, Izen::Challenge.verify(@challenge, "", now: @now + 2)
  end

  def test_question_uses_the_operator_symbol
    question = Izen::Challenge.question(
      "left" => 3, "right" => 4, "operator" => "*"
    )

    assert_equal "3 × 4", question
  end
end
