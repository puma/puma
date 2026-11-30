# frozen_string_literal: true

require "digest"
require "json"
require "prism"

class TLADrift
  ROOT = File.expand_path("../..", __dir__)
  MANIFEST = File.join(__dir__, "modeled_code.json")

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

  def update!
    @manifest["modeled"] = modeled.map { |e| e.merge("sha256" => e.delete("digest")) }
    File.write(@manifest_path, "#{JSON.pretty_generate(@manifest)}\n")
  end

  private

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
  if drifted.empty? && unlisted.empty?
    puts "Modeled code matches test/tla/ThreadPool.tla (#{drift.modeled.size} fingerprints)."
    exit
  end

  if drifted.any?
    puts "Code modeled by test/tla/ThreadPool.tla changed:"
    drifted.each { |e| puts "  #{e['file']} #{e['method']} -> TLA+ #{e['tla'].join(', ')}" }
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
  exit 1
end
