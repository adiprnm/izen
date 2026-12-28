# frozen_string_literal: true

require_relative "../test_helper"

class HealthTest < TestSupport::DatabaseTest
  def test_reports_ok_and_the_given_revision
    result = Izen::Health.call(revision: "abc123")

    assert_equal "ok", result[:status]
    assert_equal "abc123", result[:revision]
    refute result.key?(:database)
    refute result.key?(:migration)
    assert Izen::Health.ok?
  end

  def test_revision_defaults_to_unknown
    assert_equal "unknown", Izen::Health.call[:revision]
  end
end
