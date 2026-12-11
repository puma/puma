# frozen_string_literal: true

require "json"
require "open3"
require "tmpdir"

SPEC = File.join(__dir__, "ThreadPool.tla")
MODELS = Dir[File.join(__dir__, "models", "*.cfg")].sort
KNOWN = JSON.parse(File.read(File.join(__dir__, "known_violations.json")))
CHECKER = ENV.fetch("TLA_CHECKER", "tla-rs")

def command(cfg)
  case CHECKER
  when "tla-rs" then ["tla-rs", "--deadlock", "--workers", "auto", "--config", cfg, SPEC]
  when "tlc" then ["java", "-XX:+UseParallelGC", "-cp", ENV.fetch("TLA2TOOLS_JAR"), "tlc2.TLC",
    "-deadlock", "-workers", "auto", "-cleanup", "-metadir", File.join(Dir.tmpdir, "tlc-#{File.basename(cfg)}"),
    "-config", cfg, SPEC]
  else abort "Unknown TLA_CHECKER #{CHECKER.inspect}; use tla-rs or tlc"
  end
end

# TLC does not name a violated liveness property. Attribute it only when the
# config ends with a single PROPERTY/PROPERTIES declaration naming one check.
def sole_property(cfg)
  sections = File.read(cfg).gsub(/\\\*[^\n]*/, "").split(/^\s*PROPERT(?:Y|IES)\b/, -1)
  sections.last[/\A\s*(\w+)\s*\z/, 1] if sections.size == 2
end

unknown = KNOWN.keys - MODELS.map { |cfg| File.basename(cfg, ".cfg") }
abort "Unknown models in known_violations.json: #{unknown.join(', ')}" unless unknown.empty?
KNOWN.each do |name, entry|
  property = sole_property(File.join(__dir__, "models", "#{name}.cfg"))
  next if property && entry.is_a?(Hash) && entry["property"] == property &&
    entry["issue"].is_a?(Integer) && entry["issue"].positive?

  abort "#{name}: known_violations.json requires the config's sole property and a positive issue number"
end

def verdict(output, status, property)
  return [:pass, nil] if status == 0 && output.include?("Model checking completed. No error has been found.")
  return [:error, nil] unless [12, 13].include?(status) # TLC invariant / property violation

  violated = output[/(?:Invariant|Temporal property|Action property) (\w+) (?:is|was) violated/, 1]
  violated ||= property if output.include?("Temporal properties were violated")
  violated ? [:violated, violated] : [:error, nil]
end

failures = MODELS.filter_map do |cfg|
  name = File.basename(cfg, ".cfg")
  output, process = Open3.capture2e(*command(cfg))
  result, property = verdict(output, process.exitstatus, sole_property(cfg))
  expected = KNOWN.dig(name, "property")
  issue = KNOWN.dig(name, "issue")

  message =
    case [result, expected]
    in [:pass, nil] then nil
    in [:violated, String] if property == expected then nil
    in [:pass, String] then "#{expected} now holds. Verify ##{issue} and remove #{name} from known_violations.json"
    in [:violated, _] then "#{property} violated"
    else "checker did not finish:\n#{output.lines.last(20).join}"
    end

  status = message ? "FAIL" : (expected ? "XFAIL #{expected} (##{issue})" : "PASS")
  puts "#{name}: #{status}"
  "#{name}: #{message}\n#{output if result == :violated}" if message
end

if failures.any?
  puts
  puts failures
  exit 1
end

puts "#{MODELS.size - KNOWN.size} configurations passed, #{KNOWN.size} known violations reproduced."
