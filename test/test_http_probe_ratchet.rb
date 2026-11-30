# frozen_string_literal: true

require_relative "helper"
require_relative "http_probe/check_ratchet"
require "stringio"
require "tempfile"

class TestHttpProbeRatchet < PumaTest
  def sample_report(results)
    {
      "summary" => {
        "total" => results.size,
        "scored" => results.size,
        "passed" => results.count { |r| r["verdict"] == "Pass" },
        "failed" => results.count { |r| r["verdict"] == "Fail" },
        "errors" => results.count { |r| r["verdict"] == "Error" },
        "warnings" => results.count { |r| r["verdict"] == "Warn" }
      },
      "results" => results
    }
  end

  def test_parse_baseline_ignores_comments_and_blank_lines
    content = <<~TXT
      # Header comment

      COMP-FOO # Fail | RFC 9112 | some note
      SMUG-BAR
      COMP-FOO
    TXT

    assert_equal %w[COMP-FOO SMUG-BAR], HttpProbeRatchet.parse_baseline(content)
  end

  def test_evaluate_passes_when_failures_match_baseline_and_ignores_warnings
    report = sample_report([
      { "id" => "A-PASS", "verdict" => "Pass" },
      { "id" => "B-WARN", "verdict" => "Warn" },
      { "id" => "C-FAIL", "verdict" => "Fail" },
      { "id" => "D-ERR", "verdict" => "Error" }
    ])

    result = HttpProbeRatchet.evaluate(report, %w[C-FAIL D-ERR])
    assert result.ok?
    assert_empty result.regressions
    assert_empty result.stale
  end

  def test_evaluate_flags_regressions
    report = sample_report([
      { "id" => "A-PASS", "verdict" => "Pass" },
      { "id" => "B-NEW-FAIL", "verdict" => "Fail", "rfcReference" => "RFC 9112", "description" => "broke" }
    ])

    result = HttpProbeRatchet.evaluate(report, [])
    refute result.ok?
    assert_equal ["B-NEW-FAIL"], result.regressions.map { |r| r["id"] }
    assert_empty result.stale
  end

  def test_evaluate_flags_stale_baseline_entries
    report = sample_report([
      { "id" => "A-FIXED", "verdict" => "Pass", "description" => "now works" }
    ])

    result = HttpProbeRatchet.evaluate(report, ["A-FIXED"])
    refute result.ok?
    assert_empty result.regressions
    assert_equal ["A-FIXED"], result.stale.map { |r| r["id"] }
  end

  def test_evaluate_raises_on_empty_results
    assert_raises(ArgumentError) do
      HttpProbeRatchet.evaluate({ "results" => [] }, [])
    end
  end

  def test_cli_update_and_check_roundtrip
    report = sample_report([
      { "id" => "Z-PASS", "verdict" => "Pass", "description" => "ok" },
      { "id" => "B-FAIL", "verdict" => "Fail", "rfcReference" => "RFC 9112 §3", "description" => "bad" },
      { "id" => "A-WARN", "verdict" => "Warn", "description" => "lenient" }
    ])

    Tempfile.create(["results", ".json"]) do |results_file|
      Tempfile.create(["baseline", ".txt"]) do |baseline_file|
        results_file.write(JSON.generate(report))
        results_file.flush

        out = StringIO.new
        status = HttpProbeRatchet.run_cli(
          ["--results", results_file.path, "--baseline", baseline_file.path, "--update"],
          stdout: out
        )
        assert_equal 0, status
        assert_includes File.read(baseline_file.path), "B-FAIL # Fail | RFC 9112 §3 | bad"
        refute_includes File.read(baseline_file.path), "A-WARN"

        out = StringIO.new
        status = HttpProbeRatchet.run_cli(
          ["--results", results_file.path, "--baseline", baseline_file.path],
          stdout: out
        )
        assert_equal 0, status
        assert_includes out.string, "Ratchet check PASSED"
      end
    end
  end
end
