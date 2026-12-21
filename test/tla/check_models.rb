# frozen_string_literal: true

require "json"
require "open3"
require "tmpdir"

DEFAULT_SPEC = "ThreadPool.tla"
MODELS = Dir[File.join(__dir__, "models", "*.cfg")].sort
KNOWN = JSON.parse(File.read(File.join(__dir__, "known_violations.json")))
CHECKER = ENV.fetch("TLA_CHECKER", "tla-rs")

def spec_for(cfg)
  spec = File.read(cfg)[/^\\\*\s*SPEC:\s*(\S+)/, 1] || DEFAULT_SPEC
  File.join(__dir__, spec)
end

def command(cfg)
  spec = spec_for(cfg)
  case CHECKER
  when "tla-rs" then ["tla-rs", "--deadlock", "--workers", "auto", "--config", cfg, spec]
  when "tlc" then ["java", "-XX:+UseParallelGC", "-cp", ENV.fetch("TLA2TOOLS_JAR"), "tlc2.TLC",
    "-deadlock", "-workers", "auto", "-cleanup", "-metadir", File.join(Dir.tmpdir, "tlc-#{File.basename(cfg)}"),
    "-config", cfg, spec]
  else abort "Unknown TLA_CHECKER #{CHECKER.inspect}; use tla-rs or tlc"
  end
end

# Extract the sole INVARIANT/PROPERTY check from a config when it declares
# exactly one check across INVARIANTS and PROPERTIES.
def sole_check(cfg)
  text = File.read(cfg).gsub(/\\\*[^\n]*/, "")
  checks = []
  mode = nil
  text.each_line do |line|
    case line
    when /^\s*(?:INVARIANT|INVARIANTS)\b(.*)$/
      mode = :check
      checks.concat($1.scan(/\w+/))
    when /^\s*(?:PROPERTY|PROPERTIES)\b(.*)$/
      mode = :check
      checks.concat($1.scan(/\w+/))
    when /^\s*(?:SPECIFICATION|CONSTANTS?|INIT|NEXT|ACTION_CONSTRAINT|CONSTRAINT|SYMMETRY|VIEW)\b/
      mode = nil
    else
      checks.concat(line.scan(/\w+/)) if mode == :check
    end
  end
  checks.first if checks.size == 1
end

unknown = KNOWN.keys - MODELS.map { |cfg| File.basename(cfg, ".cfg") }
abort "Unknown models in known_violations.json: #{unknown.join(', ')}" unless unknown.empty?
KNOWN.each do |name, entry|
  check = sole_check(File.join(__dir__, "models", "#{name}.cfg"))
  has_ref = (entry["issue"].is_a?(Integer) && entry["issue"].positive?) ||
    (entry["note"].is_a?(String) && !entry["note"].strip.empty?)
  next if check && entry.is_a?(Hash) && entry["property"] == check && has_ref

  abort "#{name}: known_violations.json requires the config's sole check and a positive issue number or note"
end

def verdict(output, status, sole)
  return [:pass, nil] if status == 0 && output.include?("Model checking completed. No error has been found.")
  return [:error, nil] unless [12, 13].include?(status) # TLC invariant / property violation

  violated = output[/(?:Invariant|Temporal property|Action property) (\w+) (?:is|was) violated/, 1]
  violated ||= sole if output.include?("Temporal properties were violated")
  violated ? [:violated, violated] : [:error, nil]
end

failures = MODELS.filter_map do |cfg|
  name = File.basename(cfg, ".cfg")
  output, process = Open3.capture2e(*command(cfg))
  sole = sole_check(cfg)
  result, property = verdict(output, process.exitstatus, sole)
  expected = KNOWN.dig(name, "property")
  ref = KNOWN.dig(name, "issue") ? "##{KNOWN.dig(name, 'issue')}" : KNOWN.dig(name, "note")

  message =
    case [result, expected]
    in [:pass, nil] then nil
    in [:violated, String] if property == expected then nil
    in [:pass, String] then "#{expected} now holds. Verify #{ref} and remove #{name} from known_violations.json"
    in [:violated, _] then "#{property} violated"
    else "checker did not finish:\n#{output.lines.last(20).join}"
    end

  status = message ? "FAIL" : (expected ? "XFAIL #{expected} (#{ref})" : "PASS")
  puts "#{name}: #{status}"
  "#{name}: #{message}\n#{output if result == :violated}" if message
end

if failures.any?
  puts
  puts failures
  exit 1
end

puts "#{MODELS.size - KNOWN.size} configurations passed, #{KNOWN.size} known violations reproduced."
