require "bundler/setup"
require "rake/testtask"
require "rake/extensiontask"
require "rake/javaextensiontask"
require_relative 'lib/puma/detect'
require 'rubygems/package_task'
require 'bundler/gem_tasks'

begin
  # Add rubocop task
  require "rubocop/rake_task"
  RuboCop::RakeTask.new
rescue LoadError
end

gemspec = Gem::Specification.load("puma.gemspec")
Gem::PackageTask.new(gemspec).define

Rake::FileUtilsExt.verbose_flag = !!ENV['PUMA_TEST_DEBUG']
# generate extension code using Ragel (C and Java)
desc "Generate extension code (C and Java) using Ragel"
task :ragel do
  sh "ragel ext/puma_http11/http11_parser.rl -C -G2 -I ext/puma_http11 -o ext/puma_http11/http11_parser.c"
  sh "ragel ext/puma_http11/http11_parser.java.rl -J -G2 -I ext/puma_http11 -o ext/puma_http11/org/jruby/puma/Http11Parser.java"
end

namespace :ragel do
  desc "Fail if the committed parsers differ from what Ragel generates"
  task :check do
    sh "ragel --version"
    rm %w[ext/puma_http11/http11_parser.c ext/puma_http11/org/jruby/puma/Http11Parser.java]
    Rake::Task[:ragel].invoke
    sh "git diff --exit-code -- ext/puma_http11" do |ok, _|
      abort "bundle exec rake ragel changes a file" unless ok
    end
  end
end

if !Puma.jruby?
  # compile extensions using rake-compiler
  Rake::ExtensionTask.new("puma_http11", gemspec) do |ext|
    # place extension inside namespace
    ext.lib_dir = "lib/puma"

    CLEAN.include "tmp"
  end
else
  nio4r = Gem.loaded_specs.fetch("nio4r").full_gem_path
  Rake::JavaExtensionTask.new("nio4r_ext") do |ext|
    ext.ext_dir = File.join(nio4r, "ext/nio4r")
    ext.lib_dir = File.join(nio4r, "lib")
    ext.release = '8'
  end

  task "compile:nio4r_ext:java" do
    next unless ENV["CI"]

    require "json"
    releases = `curl -fsSL --max-time 10 https://rubygems.org/api/v1/versions/nio4r.json`
    next unless $?.success?

    JSON.parse(releases).each do |release|
      next unless release["platform"] == "java" && !release["prerelease"]
      next unless Gem::Version.new(release["number"]) > Gem::Version.new("2.7.5")

      abort "nio4r #{release['number']}-java is available. Remove the JRuby pin in Gemfile and the nio4r build steps in Rakefile (Puma #4457)."
    end
  rescue JSON::ParserError
    warn "Could not parse nio4r releases from RubyGems. Skipping the pin check."
  end

  # Java (JRuby)
  # ::Rake::JavaExtensionTask.source_files supplies the list of files to
  # compile.  At present, it only works with a glob prefixed with @ext_dir.
  # override it so we can select the files
  Rake::JavaExtensionTask.new("puma_http11", gemspec) do |ext|
    def ext.source_files
      if ENV["PUMA_DISABLE_SSL"]
        # uses no_ssl/PumaHttp11Service.java, removes MiniSSL.java
        FileList[
          File.join(@ext_dir, "no_ssl/PumaHttp11Service.java"),
          File.join(@ext_dir, "org/jruby/puma/EnvKey.java"),
          File.join(@ext_dir, "org/jruby/puma/Http11.java"),
          File.join(@ext_dir, "org/jruby/puma/Http11Parser.java")
        ]
      else
        FileList[
          File.join(@ext_dir, "PumaHttp11Service.java"),
          File.join(@ext_dir, "org/jruby/puma/EnvKey.java"),
          File.join(@ext_dir, "org/jruby/puma/Http11.java"),
          File.join(@ext_dir, "org/jruby/puma/Http11Parser.java"),
          File.join(@ext_dir, "org/jruby/puma/MiniSSL.java")
        ]
      end
    end

    ext.lib_dir = "lib/puma"
    ext.release = '8'
    ext.java_compiling do |spec|
      spec.files = spec.files.reject { |f| f.start_with?("ext/") }
    end
  end
end

require_relative "test/categories"

# tests require extension be compiled, but depend on the platform
if Puma.jruby?
  test_prereq = [:java, "compile:nio4r_ext"]
else
  task :compile_for_test do
    original_makeflags = ENV["MAKEFLAGS"]
    ENV["MAKEFLAGS"] = [original_makeflags, "-s"].compact.join(" ")
    Rake::Task[:compile].invoke
  ensure
    ENV["MAKEFLAGS"] = original_makeflags
  end

  test_prereq = :compile_for_test
end

# Integration = process-spawn / TestIntegration. Unit = in-process complement.
# See test/categories.rb and governance/CONTRIBUTING.md ("Running tests").
namespace :test do
  Rake::TestTask.new(:unit) do |t|
    t.description = "Run in-process (unit) tests"
    t.test_files = PumaTestCategories.unit_paths
  end

  Rake::TestTask.new(:integration) do |t|
    t.description = "Run process-spawn (integration) tests"
    t.test_files = PumaTestCategories.integration_paths
  end
end

Rake::TestTask.new(:test) do |t|
  t.description = "Run the full test suite"
end

task "test:unit" => test_prereq
task "test:integration" => test_prereq
task :test => test_prereq

task :default => [:rubocop, :test]

begin
  require "ruby_memcheck"

  RubyMemcheck.config(binary_name: "puma_http11")

  namespace :test do
    RubyMemcheck::TestTask.new(memcheck: test_prereq) do |t|
      t.description = "Run C extension tests under Valgrind with ruby_memcheck"
      # Focus on tests that exercise ext/puma_http11 (HTTP parser and MiniSSL).
      # Excludes test_puma_server_ssl_key_update.rb because it invokes gcc and a
      # standalone C peer binary, which slows Valgrind down via --trace-children=yes.
      t.test_files = FileList[
        "test/test_http10.rb",
        "test/test_http11.rb",
        "test/test_minissl.rb",
        "test/test_minissl_socket.rb",
        "test/test_puma_server_ssl.rb",
        "test/test_request_single.rb",
        "test/test_ssl_cert_expiration.rb"
      ]
    end
  end
rescue LoadError
  # ruby_memcheck is only installed when PUMA_MEMCHECK is set
end

begin
  require "duel/rake_task"
  Duel::RakeTask.new
rescue LoadError
  # Duel requires Ruby 3.4 or later
end
