# frozen_string_literal: true

require_relative "helper"
require_relative "rack_proof/check_ratchet"
require "stringio"
require "tempfile"

class TestRackProofRatchet < PumaTest
  def sample_report(failures, total_scenarios: 10)
    {
      "rack_proof" => "0.1.0",
      "server" => "puma",
      "seed" => 20_261_202,
      "pass" => failures.empty?,
      "counts" => {
        "scenarios" => total_scenarios,
        "passed" => total_scenarios - failures.size,
        "failed" => failures.size,
        "new_failures" => failures.size,
        "known_failures" => 0,
        "unsupported" => 0
      },
      "failures" => failures,
      "summary" => {
        "requirements" => {
          "total" => 100,
          "passed" => 100 - failures.flat_map { |f| f["findings"].map { |x| x["requirement"] } }.uniq.size
        }
      }
    }
  end

  def sample_failure(scenario:, input_hex:, requirements:)
    {
      "scenario" => scenario,
      "input_hex" => input_hex,
      "reproduce" => "bundle exec rack-proof run --server puma --input-hex #{input_hex}",
      "findings" => requirements.map do |req|
        {
          "requirement" => req,
          "category" => "http",
          "level" => "must",
          "source" => "RFC 9112 §3.2",
          "message" => "violated #{req}"
        }
      end
    }
  end

  def test_parse_baseline_ignores_comments_and_blank_lines
    content = <<~TXT
      # Header comment

      SEC-FOO # security | policy
      HTTP-BAR
      SEC-FOO
    TXT

    assert_equal %w[HTTP-BAR SEC-FOO], RackProofRatchet.parse_baseline(content)
  end

  def test_evaluate_passes_when_violated_requirements_match_baseline
    report = sample_report([
      sample_failure(scenario: "http/a", input_hex: "aa", requirements: %w[HTTP-A HTTP-B]),
      sample_failure(scenario: "http/a2", input_hex: "ab", requirements: %w[HTTP-A])
    ])

    result = RackProofRatchet.evaluate(report, %w[HTTP-A HTTP-B])
    assert result.ok?
    assert_empty result.regressions
    assert_empty result.stale
  end

  def test_evaluate_flags_regressions
    report = sample_report([
      sample_failure(scenario: "http/new", input_hex: "cc", requirements: %w[HTTP-NEW])
    ])

    result = RackProofRatchet.evaluate(report, [])
    refute result.ok?
    assert_equal ["HTTP-NEW"], result.regressions.map { |r| r["requirement"] }
    assert_empty result.stale
  end

  def test_evaluate_flags_stale_baseline_entries
    report = sample_report([])

    result = RackProofRatchet.evaluate(report, ["HTTP-FIXED"])
    refute result.ok?
    assert_empty result.regressions
    assert_equal ["HTTP-FIXED"], result.stale
  end

  def test_evaluate_raises_on_empty_scenarios
    assert_raises(ArgumentError) do
      RackProofRatchet.evaluate({ "counts" => { "scenarios" => 0 }, "failures" => [] }, [])
    end
  end

  def test_cli_update_and_check_roundtrip
    report = sample_report([
      sample_failure(scenario: "http/a", input_hex: "aa", requirements: %w[HTTP-A]),
      sample_failure(scenario: "sec/b", input_hex: "bb", requirements: %w[SEC-B])
    ])

    Tempfile.create(["results", ".json"]) do |results_file|
      Tempfile.create(["baseline", ".txt"]) do |baseline_file|
        results_file.write(JSON.generate(report))
        results_file.flush

        out = StringIO.new
        status = RackProofRatchet.run_cli(
          ["--results", results_file.path, "--baseline", baseline_file.path, "--update"],
          stdout: out
        )
        assert_equal 0, status
        content = File.read(baseline_file.path)
        assert_includes content, "HTTP-A # http | RFC 9112 §3.2"
        assert_includes content, "SEC-B # http | RFC 9112 §3.2"

        out = StringIO.new
        status = RackProofRatchet.run_cli(
          ["--results", results_file.path, "--baseline", baseline_file.path],
          stdout: out
        )
        assert_equal 0, status
        assert_includes out.string, "Ratchet check PASSED"
      end
    end
  end

  def test_format_baseline_uses_jruby_header_for_jruby_baseline
    report = sample_report([
      sample_failure(scenario: "http/a", input_hex: "aa", requirements: %w[HTTP-A])
    ])

    content = RackProofRatchet.format_baseline(
      report,
      baseline_path: "test/rack_proof/expected_failures_jruby.txt"
    )
    assert_includes content, "Expected rack-proof violated requirements for Puma (JRuby)."
    assert_includes content, "--baseline test/rack_proof/expected_failures_jruby.txt --update"
  end
end
