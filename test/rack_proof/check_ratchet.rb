#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'optparse'

# Compares rack-proof JSON results against a committed baseline of expected
# violated requirement IDs (test/rack_proof/expected_failures.txt) to enforce
# a one-way compliance ratchet:
#
# - Any violated requirement not listed in the baseline fails the check
#   (regression).
# - Any baseline requirement that is no longer violated also fails the check
#   so the contributor removes it and tightens the ratchet.
# - Recommendations (non-mandatory SHOULD/MAY) are not ratcheted.
module RackProofRatchet
  MAX_SCENARIOS_PER_REQ = 8

  def baseline_header(baseline_path = 'test/rack_proof/expected_failures.txt')
    runtime = baseline_path.to_s.include?('jruby') ? 'JRuby' : 'MRI'
    <<~TEXT
      # Expected rack-proof violated requirements for Puma (#{runtime}).
      #
      # This file is a one-way compliance ratchet enforced by test/rack_proof/run.
      # - If a PR violates a new requirement not listed here, CI fails.
      # - If a PR fixes all scenarios for a requirement listed here, CI fails until
      #   you remove its line from this file.
      # - Recommendations (non-mandatory SHOULD/MAY) are not listed here.
      #
      # Format: one requirement ID per line, sorted alphabetically. Comments start with '#'.
      # To regenerate after intentionally bumping the pinned rack-proof commit:
      #   ruby test/rack_proof/check_ratchet.rb --results results.json --baseline #{baseline_path} --update
    TEXT
  end

  module_function :baseline_header

  HEADER = baseline_header

  Result = Struct.new(:counts, :summary, :regressions, :stale, :actual_requirements, keyword_init: true) do
    def ok?
      regressions.empty? && stale.empty?
    end
  end

  module_function

  def parse_baseline(content)
    content.each_line.map { |line| line.sub(/#.*/, '').strip }.reject(&:empty?).uniq.sort
  end

  def extract_violations(report)
    counts = report['counts']
    unless counts.is_a?(Hash) && counts['scenarios'].is_a?(Integer) && counts['scenarios'].positive?
      raise ArgumentError, 'rack-proof report contains no scenarios'
    end

    raw_failures = report['failures']
    raise ArgumentError, 'rack-proof report is missing failures array' unless raw_failures.is_a?(Array)

    by_req = {}
    raw_failures.each do |scenario_failure|
      scenario = scenario_failure['scenario'] || scenario_failure['input_hex'].to_s[0, 24]
      reproduce = scenario_failure['reproduce']

      scenario_failure.fetch('findings').each do |finding|
        req = finding.fetch('requirement')
        entry = (by_req[req] ||= {
          'requirement' => req,
          'category' => finding['category'],
          'source' => finding['source'],
          'message' => finding['message'],
          'reproduce' => reproduce,
          'scenarios' => []
        })
        entry['scenarios'] << scenario unless entry['scenarios'].include?(scenario)
      end
    end

    by_req.sort.to_h
  end

  def format_baseline(report, baseline_path: 'test/rack_proof/expected_failures.txt')
    violations = extract_violations(report)
    entries = violations.map do |req, info|
      note = [info['category'], info['source']].compact.reject(&:empty?).join(' | ')
      note.empty? ? req : "#{req} # #{note}"
    end

    "#{[baseline_header(baseline_path).chomp, '', *entries].join("\n")}\n"
  end

  def evaluate(report, expected_ids)
    violations = extract_violations(report)
    actual_ids = violations.keys.sort
    expected = expected_ids.uniq.sort

    Result.new(
      counts: report['counts'] || {},
      summary: report['summary'] || {},
      regressions: (actual_ids - expected).map { |id| violations[id] },
      stale: expected - actual_ids,
      actual_requirements: actual_ids
    )
  end

  def format_report(result, baseline_path)
    c = result.counts
    reqs = result.summary['requirements'] || {}
    req_note =
      if reqs['passed'] && reqs['total']
        " (#{reqs['passed']}/#{reqs['total']} mandatory requirements passed)"
      else
        ''
      end

    lines = [
      "Rack Proof summary: #{c['passed']}/#{c['scenarios']} scenarios passed, " \
      "#{c['failed']} failed, #{c['unsupported']} unsupported#{req_note}"
    ]

    if result.ok?
      lines << "Ratchet check PASSED (#{result.actual_requirements.size} expected violated requirements)."
      return "#{lines.join("\n")}\n"
    end

    if result.regressions.any?
      lines << ''
      lines << "REGRESSIONS (#{result.regressions.size} unexpected violated requirement#{'s' unless result.regressions.size == 1}):"
      result.regressions.each do |info|
        meta = [info['category'], info['source']].compact.reject(&:empty?).join(', ')
        header = meta.empty? ? info['requirement'] : "#{info['requirement']} (#{meta})"
        scenarios = info['scenarios']
        shown = scenarios.first(MAX_SCENARIOS_PER_REQ).join(', ')
        extra = scenarios.size > MAX_SCENARIOS_PER_REQ ? " and #{scenarios.size - MAX_SCENARIOS_PER_REQ} more" : ''
        lines << "  - #{header} — #{scenarios.size} failing scenario#{'s' unless scenarios.size == 1}"
        lines << "      scenarios: #{shown}#{extra}"
        lines << "      detail:    #{info['message']}" if info['message']
        lines << "      reproduce: #{info['reproduce']}" if info['reproduce']
      end
    end

    if result.stale.any?
      lines << ''
      lines << "STALE BASELINE ENTRIES (#{result.stale.size} expected requirement#{'s' unless result.stale.size == 1} no longer violated):"
      result.stale.each do |id|
        lines << "  - #{id}"
      end
      lines << ''
      lines << "Remove the fixed requirement IDs above from #{baseline_path} to tighten the ratchet."
    end

    "#{lines.join("\n")}\n"
  end

  def run_cli(argv, stdout: $stdout, stderr: $stderr)
    options = { baseline: File.expand_path('expected_failures.txt', __dir__), update: false }

    parser = OptionParser.new do |opts|
      opts.banner = "Usage: ruby #{File.basename($PROGRAM_NAME)} --results FILE [--baseline FILE] [--update]"
      opts.on('--results FILE', 'Path to rack-proof JSON results file') { |v| options[:results] = v }
      opts.on('--baseline FILE', 'Path to expected failures baseline file') { |v| options[:baseline] = v }
      opts.on('--update', 'Overwrite baseline file with currently violated requirements') { options[:update] = true }
    end
    parser.parse!(argv)

    unless options[:results]
      stderr.puts parser.banner
      return 2
    end

    report = JSON.parse(File.read(options[:results]))

    if options[:update]
      violations = extract_violations(report)
      File.write(options[:baseline], format_baseline(report, baseline_path: options[:baseline]))
      stdout.puts "Updated #{options[:baseline]} with #{violations.size} violated requirements."
      return 0
    end

    result = evaluate(report, parse_baseline(File.read(options[:baseline])))
    text = format_report(result, options[:baseline])
    stdout.puts text

    if (summary_path = ENV['GITHUB_STEP_SUMMARY']) && !summary_path.empty?
      runtime = options[:baseline].to_s.include?('jruby') ? 'JRuby' : 'MRI'
      File.write(summary_path, "## Rack Proof Compliance Ratchet (#{runtime})\n\n```\n#{text.chomp}\n```\n", mode: 'a')
    end

    result.ok? ? 0 : 1
  end
end

exit RackProofRatchet.run_cli(ARGV) if $PROGRAM_NAME == __FILE__
