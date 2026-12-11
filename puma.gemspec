require_relative "lib/puma/const"
require_relative "test/gem_manifest"

Gem::Specification.new do |s|
  s.name = "puma"
  s.version = Puma::Const::PUMA_VERSION
  s.authors = ["Evan Phoenix"]
  s.description = <<~DESCRIPTION
    Puma is a simple, fast, multi-threaded, and highly parallel HTTP 1.1 server
    for Ruby/Rack applications. Puma is intended for use in both development and
    production environments. It's great for highly parallel Ruby implementations such as
    JRuby and TruffleRuby as well as as providing process worker support to support CRuby well.
  DESCRIPTION
  s.summary = "A Ruby/Rack web server built for parallelism."
  s.email = ["evan@phx.io"]
  s.executables = ["puma", "pumactl"]
  s.extensions = ["ext/puma_http11/extconf.rb"]
  s.add_runtime_dependency "nio4r", "~> 2.0"
  s.files = PumaGemManifest.shipped(`git ls-files -z`.split("\0"))
  s.homepage = "https://puma.io"

  s.metadata = {
    "bug_tracker_uri" => "https://github.com/puma/puma/issues",
    "changelog_uri" => "https://github.com/puma/puma/releases/tag/v#{s.version}",
    "homepage_uri" => "https://puma.io",
    "source_code_uri" => "https://github.com/puma/puma",
    "rubygems_mfa_required" => "true",
    "msys2_mingw_dependencies" => "openssl"
  }

  s.license = "BSD-3-Clause"
  s.required_ruby_version = Gem::Requirement.new(">= 3.0")
end
