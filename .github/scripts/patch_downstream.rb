#!/usr/bin/env ruby
# frozen_string_literal: true

require "optparse"

module PatchDownstream
  PUMA_GEM = /^gem ['"]puma['"].*$/

  module_function

  def puma_gem(path: nil, repo: nil, ref: nil)
    return "gem 'puma', path: #{File.expand_path(path).inspect}" if path

    "gem 'puma', git: 'https://github.com/#{repo}.git', ref: '#{ref}'"
  end

  def substitute(content, pattern, replacement, file)
    raise ArgumentError, "#{file}: nothing matches #{pattern.inspect}" unless content.match?(pattern)

    content.sub(pattern, replacement)
  end

  def rack_conform(puma)
    { "gems/puma-head-rack-v3.rb" => ->(s, f) { substitute(s, PUMA_GEM, puma, f) } }
  end

  def turbo_rails(puma)
    {
      "Gemfile" => lambda do |s, f|
        s = substitute(s, PUMA_GEM, puma, f)
        s = substitute(s, /^gem 'rack'$/, <<~RUBY.chomp, f)
          if RUBY_PATCHLEVEL == -1
            gem 'rack', git: 'https://github.com/rack/rack', ref: 'main'
          else
            gem 'rack'
          end
        RUBY
        s = substitute(s, /^(\s*)gem ['"]sqlite3['"].*$/, "\\1gem 'sqlite3', '~> 2.7'", f)
        s = substitute(s, /^(\s*)gem ['"]rexml['"]$/, "\\1gem 'rexml'\n\\1gem 'minitest-mock'", f)
        "#{s.chomp}\ngem \"json\", \"~> 2.18\"\n"
      end,
      "test/application_system_test_case.rb" => lambda do |s, f|
        substitute(s, "Silent: true", "Silent: false, Threads: '1:4'", f)
      end
    }
  end

  PROJECTS = { "rack-conform" => method(:rack_conform), "turbo-rails" => method(:turbo_rails) }.freeze

  def patch(project, dir, puma)
    PROJECTS.fetch(project).call(puma).each do |file, edit|
      path = File.join(dir, file)
      File.write(path, edit.call(File.read(path), file))
    end
  end

  def cli(argv, err: $stderr)
    options = {}
    parser = OptionParser.new do |opts|
      opts.banner = "Usage: patch_downstream.rb #{PROJECTS.keys.join('|')} DIR (--puma-path PATH | --puma-repo OWNER/REPO --puma-ref SHA)"
      opts.on("--puma-path PATH", "Use a local Puma checkout") { |v| options[:path] = v }
      opts.on("--puma-repo REPO", "Use Puma from this GitHub repository") { |v| options[:repo] = v }
      opts.on("--puma-ref SHA", "Commit of --puma-repo to use") { |v| options[:ref] = v }
    end
    project, dir = parser.parse!(argv)

    unless PROJECTS.key?(project) && dir && (options[:path] || (options[:repo] && options[:ref]))
      err.puts parser.banner
      return 2
    end

    patch(project, dir, puma_gem(**options))
    0
  rescue ArgumentError => e
    err.puts e.message
    1
  end
end

exit(PatchDownstream.cli(ARGV)) if __FILE__ == $PROGRAM_NAME
