#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'optparse'

# Compares Http11Probe JSON results against a committed baseline of expected
# failures/errors (test/http_probe/expected_failures.txt) to enforce a one-way
# compliance ratchet:
#
# - Any Fail/Error not listed in the baseline fails the check (regression).
# - Any baseline entry that no longer fails/errors fails the check so the
#   contributor removes it and tightens the ratchet.
# - Warn verdicts are reported for visibility but not ratcheted, because
#   Http11Probe uses Warn for RFC-permitted lenient behavior.
module HttpProbeRatchet
  FAILURE_VERDICTS = %w[Fail Error].freeze

  HEADER = <<~TEXT
    # Expected Http11Probe failures and errors for Puma (MRI).
    #
    # This file is a one-way compliance ratchet enforced by .github/workflows/http_probe.yml.
    # - If a PR introduces a new Fail/Error not listed here, CI fails.
    # - If a PR fixes a test listed here, CI fails until you remove its line from this file.
    # - Warn verdicts are not listed here (Http11Probe uses Warn for RFC-allowed leniency).
    #
    # Format: one test ID per line, sorted alphabetically. Comments start with '#'.
    # To regenerate after intentionally bumping the pinned Http11Probe commit:
    #   ruby test/http_probe/check_ratchet.rb --results results.json --baseline test/http_probe/expected_failures.txt --update
  TEXT

  Result = Struct.new(:summary, :regressions, :stale, :actual_failures, keyword_init: true) do
    def ok?
      regressions.empty? && stale.empty?
    end
  end

  module_function

  def parse_baseline(content)
    content.each_line.map { |line| line.sub(/#.*/, '').strip }.reject(&:empty?).uniq.sort
  end

  def extract_results(report)
    results = report['results']
    raise ArgumentError, 'Http11Probe report contains no results' unless results.is_a?(Array) && !results.empty?

    results
  end

  def failing_results(results)
    results.select { |r| FAILURE_VERDICTS.include?(r['verdict']) }.sort_by { |r| r['id'] }
  end

  def format_baseline(results)
    entries = failing_results(results).map do |r|
      note = [r['verdict'], r['rfcReference'], r['description']].compact.reject(&:empty?).join(' | ')
      note.empty? ? r['id'] : "#{r['id']} # #{note}"
    end

    "#{[HEADER.chomp, '', *entries].join("\n")}\n"
  end

  def evaluate(report, expected_ids)
    results = extract_results(report)
    by_id = results.to_h { |r| [r['id'], r] }

    actual_failures = failing_results(results).map { |r| r['id'] }.uniq
    expected = expected_ids.uniq.sort

    Result.new(
      summary: report['summary'] || {},
      regressions: (actual_failures - expected).map { |id| by_id[id] },
      stale: (expected - actual_failures).map { |id| by_id[id] || { 'id' => id, 'verdict' => 'Removed' } },
      actual_failures: actual_failures
    )
  end

  def format_report(result, baseline_path)
    s = result.summary
    lines = [
      "Http11Probe summary: #{s['passed']}/#{s['scored']} scored passed, " \
      "#{s['failed']} failed, #{s['errors']} errors, #{s['warnings']} warnings " \
      "(#{s['total']} total)"
    ]

    if result.ok?
      lines << "Ratchet check PASSED (#{result.actual_failures.size} expected failures/errors)."
      return "#{lines.join("\n")}\n"
    end

    if result.regressions.any?
      lines << ''
      lines << "REGRESSIONS (#{result.regressions.size} unexpected Fail/Error verdicts):"
      result.regressions.each do |r|
        meta = [
          ("(#{r['rfcReference']})" if r['rfcReference']),
          ("status=#{r['statusCode']}" if r['statusCode'])
        ].compact.join(' ')
        detail = meta.empty? ? '' : " #{meta}"
        lines << "  - #{r['id']} [#{r['verdict']}]#{detail} — #{r['description']}"
      end
    end

    if result.stale.any?
      lines << ''
      lines << "STALE BASELINE ENTRIES (#{result.stale.size} expected failures no longer fail):"
      result.stale.each do |r|
        desc = r['description'] ? " — #{r['description']}" : ''
        lines << "  - #{r['id']} [now #{r['verdict']}]#{desc}"
      end
      lines << ''
      lines << "Remove the fixed test IDs above from #{baseline_path} to tighten the ratchet."
    end

    "#{lines.join("\n")}\n"
  end

  def run_cli(argv, stdout: $stdout, stderr: $stderr)
    options = { baseline: File.expand_path('expected_failures.txt', __dir__), update: false }

    parser = OptionParser.new do |opts|
      opts.banner = "Usage: ruby #{File.basename($PROGRAM_NAME)} --results FILE [--baseline FILE] [--update]"
      opts.on('--results FILE', 'Path to Http11Probe JSON results file') { |v| options[:results] = v }
      opts.on('--baseline FILE', 'Path to expected failures baseline file') { |v| options[:baseline] = v }
      opts.on('--update', 'Overwrite baseline file with current failures/errors') { options[:update] = true }
    end
    parser.parse!(argv)

    unless options[:results]
      stderr.puts parser.banner
      return 2
    end

    report = JSON.parse(File.read(options[:results]))

    if options[:update]
      results = extract_results(report)
      File.write(options[:baseline], format_baseline(results))
      stdout.puts "Updated #{options[:baseline]} with #{failing_results(results).size} failing/erroring tests."
      return 0
    end

    result = evaluate(report, parse_baseline(File.read(options[:baseline])))
    text = format_report(result, options[:baseline])
    stdout.puts text

    if (summary_path = ENV['GITHUB_STEP_SUMMARY']) && !summary_path.empty?
      File.write(summary_path, "## Http11Probe Compliance Ratchet\n\n```\n#{text.chomp}\n```\n", mode: 'a')
    end

    result.ok? ? 0 : 1
  end
end

exit HttpProbeRatchet.run_cli(ARGV) if $PROGRAM_NAME == __FILE__
