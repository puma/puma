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

  Result = Struct.new(:ok, :summary, :regressions, :stale, :actual_failures, keyword_init: true)

  module_function

  def parse_baseline(content)
    ids = []
    content.each_line do |line|
      id = line.split('#', 2).first.to_s.strip
      ids << id unless id.empty?
    end
    ids.uniq.sort
  end

  def format_baseline(results)
    failing = results
      .select { |r| FAILURE_VERDICTS.include?(r['verdict']) }
      .sort_by { |r| r['id'] }

    lines = [HEADER.chomp, '']
    failing.each do |r|
      note = [r['verdict'], r['rfcReference'], r['description']].compact.reject(&:empty?).join(' | ')
      lines << (note.empty? ? r['id'] : "#{r['id']} # #{note}")
    end
    "#{lines.join("\n")}\n"
  end

  def evaluate(report, expected_ids)
    results = report['results']
    raise ArgumentError, 'Http11Probe report contains no results' if !results.is_a?(Array) || results.empty?

    by_id = {}
    results.each { |r| by_id[r['id']] = r }

    actual_failures = results
      .select { |r| FAILURE_VERDICTS.include?(r['verdict']) }
      .map { |r| r['id'] }
      .uniq
      .sort

    expected = expected_ids.uniq.sort
    regression_ids = actual_failures - expected
    stale_ids = expected - actual_failures

    regressions = regression_ids.map { |id| by_id[id] }
    stale = stale_ids.map { |id| by_id[id] || { 'id' => id, 'verdict' => 'Removed' } }

    Result.new(
      ok: regressions.empty? && stale.empty?,
      summary: report['summary'] || {},
      regressions: regressions,
      stale: stale,
      actual_failures: actual_failures
    )
  end

  def format_report(result, baseline_path)
    s = result.summary
    out = +""
    out << "Http11Probe summary: "
    out << "#{s['passed']}/#{s['scored']} scored passed, "
    out << "#{s['failed']} failed, #{s['errors']} errors, #{s['warnings']} warnings "
    out << "(#{s['total']} total)\n"

    if result.ok
      out << "Ratchet check PASSED (#{result.actual_failures.size} expected failures/errors).\n"
      return out
    end

    unless result.regressions.empty?
      out << "\nREGRESSIONS (#{result.regressions.size} unexpected Fail/Error verdicts):\n"
      result.regressions.each do |r|
        out << "  - #{r['id']} [#{r['verdict']}]"
        out << " (#{r['rfcReference']})" if r['rfcReference']
        out << " status=#{r['statusCode']}" if r['statusCode']
        out << " — #{r['description']}\n"
      end
    end

    unless result.stale.empty?
      out << "\nSTALE BASELINE ENTRIES (#{result.stale.size} expected failures no longer fail):\n"
      result.stale.each do |r|
        out << "  - #{r['id']} [now #{r['verdict']}]"
        out << " — #{r['description']}" if r['description']
        out << "\n"
      end
      out << "\nRemove the fixed test IDs above from #{baseline_path} to tighten the ratchet.\n"
    end

    out
  end

  def run_cli(argv, stdout: $stdout, stderr: $stderr)
    options = {
      baseline: File.expand_path('expected_failures.txt', __dir__),
      update: false
    }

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
      results = report['results']
      raise ArgumentError, 'Http11Probe report contains no results' if !results.is_a?(Array) || results.empty?

      File.write(options[:baseline], format_baseline(results))
      count = results.count { |r| FAILURE_VERDICTS.include?(r['verdict']) }
      stdout.puts "Updated #{options[:baseline]} with #{count} failing/erroring tests."
      return 0
    end

    expected_ids = parse_baseline(File.read(options[:baseline]))
    result = evaluate(report, expected_ids)
    text = format_report(result, options[:baseline])
    stdout.puts text

    if ENV['GITHUB_STEP_SUMMARY'] && !ENV['GITHUB_STEP_SUMMARY'].empty?
      File.open(ENV['GITHUB_STEP_SUMMARY'], 'a') do |f|
        f.puts "## Http11Probe Compliance Ratchet"
        f.puts
        f.puts "```"
        f.puts text.chomp
        f.puts "```"
      end
    end

    result.ok ? 0 : 1
  end
end

if $PROGRAM_NAME == __FILE__
  exit HttpProbeRatchet.run_cli(ARGV)
end
