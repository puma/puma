# frozen_string_literal: true

require "digest"
require "json"
require "prism"

class TLADrift
  ROOT = File.expand_path("../..", __dir__)
  MANIFEST = File.join(__dir__, "modeled_code.json")
  DEFAULT_SPEC = "ThreadPool.tla"
  MODELS_DIR = File.join(__dir__, "models")

  def initialize(manifest = MANIFEST)
    @manifest_path = manifest
    @manifest = JSON.parse(File.read(manifest))
  end

  def modeled
    @manifest.fetch("modeled").map do |entry|
      source = method_source(entry.fetch("file"), entry.fetch("method"), entry["contains"])
      entry.merge("digest" => Digest::SHA256.hexdigest(source)[0, 16])
    end
  end

  def drifted
    modeled.reject { |e| e["digest"] == e["sha256"] }
  end

  def unlisted
    listed = (@manifest.fetch("modeled") + @manifest.fetch("unmodeled")).map { |e| [e["file"], e["method"]] }
    @manifest.fetch("complete_files").flat_map do |file|
      methods_in(file).map { |m| [file, m] }
    end - listed
  end

  def manifest_errors
    operators_by_spec = Hash.new { |h, spec| h[spec] = spec_operators(spec) }
    configs = model_configs
    errors = []

    @manifest.fetch("modeled").each do |entry|
      spec = entry.fetch("spec", DEFAULT_SPEC)
      operators = operators_by_spec[spec]
      label = "#{entry['file']} #{entry['method']} (#{spec})"
      tla = Array(entry["tla"])
      props = Array(entry["properties"])
      cfgs = Array(entry["configs"])

      errors << "#{label}: missing tla operators" if tla.empty?
      (tla - operators).each { |op| errors << "#{label}: unknown TLA+ operator #{op}" }

      errors << "#{label}: missing properties" if props.empty?
      (props - operators).each { |prop| errors << "#{label}: unknown TLA+ property #{prop}" }

      errors << "#{label}: missing configs" if cfgs.empty?
      cfgs.each do |cfg|
        unless configs.key?(cfg)
          errors << "#{label}: unknown config #{cfg}"
          next
        end
        if configs[cfg][:spec] != spec
          errors << "#{label}: config #{cfg} targets #{configs[cfg][:spec]}, expected #{spec}"
          next
        end
        if (props & configs[cfg][:checks]).empty?
          errors << "#{label}: config #{cfg} checks none of #{props.join(', ')}"
        end
      end
    end

    @manifest.fetch("unmodeled").each do |entry|
      reason = entry["reason"]
      if !reason.is_a?(String) || reason.strip.empty?
        errors << "#{entry['file']} #{entry['method']}: unmodeled entry missing reason"
      end
    end

    errors
  end

  def update!
    @manifest["modeled"] = modeled.map { |e| e.merge("sha256" => e.delete("digest")) }
    File.write(@manifest_path, "#{JSON.pretty_generate(@manifest)}\n")
  end

  private

  def spec_operators(spec)
    File.read(File.join(__dir__, spec)).scan(/^([A-Z]\w*)(?:\([^)]*\))?\s*==/).flatten.uniq
  end

  def model_configs
    Dir[File.join(MODELS_DIR, "*.cfg")].each_with_object({}) do |path, hash|
      name = File.basename(path, ".cfg")
      raw = File.read(path)
      spec = raw[/^\\\*\s*SPEC:\s*(\S+)/, 1] || DEFAULT_SPEC
      text = raw.gsub(/\\\*[^\n]*/, "")
      checks = []
      mode = nil
      text.each_line do |line|
        case line
        when /^\s*(?:INVARIANT|INVARIANTS|PROPERTY|PROPERTIES)\b(.*)$/
          mode = :check
          checks.concat($1.scan(/\w+/))
        when /^\s*(?:SPECIFICATION|CONSTANTS?|INIT|NEXT|ACTION_CONSTRAINT|CONSTRAINT|SYMMETRY|VIEW)\b/
          mode = nil
        else
          checks.concat(line.scan(/\w+/)) if mode == :check
        end
      end
      hash[name] = { spec: spec, checks: checks.uniq }
    end
  end

  def parse(file)
    Prism.parse_file(File.join(ROOT, file)).value
  end

  def method_source(file, method, contains)
    owner, name = method.split("#")
    node = each_method(parse(file)).find { |scope, n| n.name.to_s == name && scope.last(1) == owner.split("::").last(1) }&.last
    raise "#{method} not found in #{file}" unless node

    source = node.slice
    return normalize(source) unless contains

    lines = source.lines
    start = lines.index { |l| l.include?(contains) } or raise "#{contains.inspect} not found in #{method}"
    indent = lines[start][/\A */].size
    finish = (start + 1...lines.size).find { |i| lines[i].strip == "end" && lines[i][/\A */].size == indent }
    normalize(lines[start..finish].join)
  end

  def methods_in(file)
    each_method(parse(file)).map { |scope, node| "#{scope.last}##{node.name}" }
  end

  def each_method(node, scope = [], found = [])
    case node
    when Prism::ClassNode, Prism::ModuleNode
      scope += [node.constant_path.slice]
    when Prism::DefNode
      found << [scope, node]
    end
    node.compact_child_nodes.each { |child| each_method(child, scope, found) }
    found
  end

  def normalize(source)
    Prism.parse(source).comments.reverse_each do |comment|
      loc = comment.location
      source = source.byteslice(0, loc.start_offset) + source.byteslice(loc.end_offset..)
    end
    source.lines.map(&:strip).reject(&:empty?).join("\n")
  end
end

if $PROGRAM_NAME == __FILE__
  drift = TLADrift.new
  if ARGV.include?("--update")
    drift.update!
    puts "Updated #{TLADrift::MANIFEST}"
    exit
  end

  drifted = drift.drifted
  unlisted = drift.unlisted
  errors = drift.manifest_errors
  if drifted.empty? && unlisted.empty? && errors.empty?
    puts "Modeled code matches test/tla/*.tla (#{drift.modeled.size} fingerprints, coverage manifest valid)."
    exit
  end

  if drifted.any?
    puts "Code modeled by test/tla/*.tla changed:"
    drifted.each { |e| puts "  #{e['file']} #{e['method']} -> #{e.fetch('spec', TLADrift::DEFAULT_SPEC)} #{e['tla'].join(', ')}" }
    puts
    puts "Update the TLA+ operators listed above to match, run the model checker,"
    puts "then refresh the fingerprints with: ruby test/tla/check_drift.rb --update"
  end

  if unlisted.any?
    puts "Methods not listed in test/tla/modeled_code.json:"
    unlisted.each { |file, method| puts "  #{file} #{method}" }
    puts
    puts "Add each one to \"modeled\" with the TLA+ operators that model it,"
    puts "or to \"unmodeled\" with the reason the model can ignore it."
  end

  if errors.any?
    puts "Coverage manifest errors in test/tla/modeled_code.json:"
    errors.each { |err| puts "  #{err}" }
  end
  exit 1
end
