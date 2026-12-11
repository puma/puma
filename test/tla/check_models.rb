# frozen_string_literal: true

require "open3"
require "tmpdir"

SPEC = File.join(__dir__, "ThreadPool.tla")
MODELS = Dir[File.join(__dir__, "models", "*.cfg")].sort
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

def expected_violation(cfg)
  File.read(cfg)[/^\\\* expect: (\S+) violated by (\S+)/] && [$1, $2]
end

def verdict(output, cfg)
  return [:pass, nil] if output.include?("Model checking completed. No error has been found.")

  violated = output[/(?:Invariant|Temporal property|Action property) (\w+) (?:is|was) violated/, 1]
  violated ||= File.read(cfg)[/^PROPERTIES\s+(\w+)\s*\z/, 1] if output.include?("Temporal properties were violated")
  violated ? [:violated, violated] : [:error, nil]
end

failures = MODELS.filter_map do |cfg|
  name = File.basename(cfg, ".cfg")
  output, = Open3.capture2e(*command(cfg))
  result, property = verdict(output, cfg)
  expected, reference = expected_violation(cfg)

  message =
    case [result, expected]
    in [:pass, nil] then nil
    in [:violated, String] if property == expected then nil
    in [:pass, String] then "#{expected} now holds. #{reference} may be fixed: remove the expect line from #{name}.cfg"
    in [:violated, _] then "#{property} violated"
    else "checker did not finish:\n#{output.lines.last(20).join}"
    end

  status = message ? "FAIL" : (expected ? "ok (known violation, #{reference})" : "ok")
  puts "#{name}: #{status}"
  "#{name}: #{message}\n#{output if result == :violated}" if message
end

if failures.any?
  puts
  puts failures
  exit 1
end
