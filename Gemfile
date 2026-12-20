source "https://rubygems.org"

gemspec

gem "rake-compiler"

gem "json", "~> 2.18"
gem "minitest", ">= 5.26"
gem "minitest-retry"
gem "minitest-proveit"
gem "minitest-stub-const"
gem "concurrent-ruby", "~> 1.3"

if RUBY_ENGINE == "jruby"
  gem "nio4r", github: "socketry/nio4r", ref: "1159e068a8ba8e53864cba8d40405257275dd712"
else
  gem "nio4r", "~> 2.7"
end

if ENV['PUMA_CI_RACK']&.strip == 'rack2'
  gem "rack"  , "~> 2.2"
  gem "rackup", "~> 1.0"
## Temporarily disable using rack & rackup main branches
#elsif RUBY_PATCHLEVEL == -1
#  gem "rack"  , github: "rack/rack"  , branch: "main"
#  gem "rackup", github: "rack/rackup", branch: "main"
else
  gem "rack"  , "~> 3.2"
  gem "rackup", "~> 2.3"
end

gem "jruby-openssl", :platform => "jruby"

unless ENV['PUMA_NO_RUBOCOP'] || RUBY_PLATFORM.include?('mswin')
  gem "rubocop"
  gem 'rubocop-performance', require: false
end

if Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("3.2")
  gem "minitest-mock"
end

if Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("3.5")
  gem "logger"
  if ::Gem.win_platform?
    gem "fiddle"
  end
end

gem 'm'
gem "localhost", require: false

# Duel requires Ruby 3.4 or later. It's only run on CRuby, and StackProf
# doesn't build on Windows.
if RUBY_ENGINE == "ruby" && !::Gem.win_platform? && Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("3.4")
  gem "duel", "~> 0.3.2"
  gem "stackprof"
end

if ENV['PUMA_MEMCHECK']
  gem "ruby_memcheck"
end

gem "flay", require: false
