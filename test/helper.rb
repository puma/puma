# frozen_string_literal: true
# Copyright (c) 2011 Evan Phoenix
# Copyright (c) 2005 Zed A. Shaw

# WIth GitHub Actions, OS's `/tmp` folder may be on a HDD, while
# ENV['RUNNER_TEMP'] is an SSD.  Faster.
if ENV['GITHUB_ACTIONS'] == 'true'
  ENV['TMPDIR'] = ENV['RUNNER_TEMP']
end

if Process.respond_to?(:getrlimit)
  soft_limit, _ = Process.getrlimit(:NOFILE)

  if soft_limit < 1024
    warn "WARNING: File descriptor limit is #{soft_limit}, which may cause test failures."
    warn "Run 'ulimit -n 4096' to increase the limit for the current terminal session. See governance/CONTRIBUTING.md for details."
    warn ""
  end
end

require "etc"
require "securerandom"

require_relative "minitest/verbose"
require "minitest/autorun"
require "minitest/pride"
require "minitest/proveit"
require "minitest/stub_const"
require "minitest/mock" unless defined?(::Minitest::Mock)
require "net/http"
require_relative "helpers/test_puma/assertions"

Thread.abort_on_exception = true

$debugging_info = []

require "puma"
require "puma/detect"
require "puma/response"
require "puma/client"

# Wire-level guard: fail any test where Puma emits an HTTP response header
# name containing uppercase ASCII letters.
module LowercaseResponseHeadersGuard
  def self.assert_lowercase_headers!(str)
    return unless str.is_a?(String)

    bytes = str.b
    return unless bytes.start_with?("HTTP/1.")

    head_end = bytes.index("\r\n\r\n")
    return unless head_end

    lines = bytes.byteslice(0, head_end).split("\r\n")
    lines.drop(1).each do |line|
      name, = line.split(":", 2)
      if name && /[A-Z]/.match?(name)
        raise "Uppercase response header emitted: #{line.inspect}"
      end
    end
    nil
  end

  module Response
    private

    def fast_write_str(socket, str)
      LowercaseResponseHeadersGuard.assert_lowercase_headers!(str)
      super
    end
  end

  module Client
    private

    def write_interim(str)
      LowercaseResponseHeadersGuard.assert_lowercase_headers!(str)
      super
    end
  end
end

Puma::Response.prepend LowercaseResponseHeadersGuard::Response
Puma::Client.prepend LowercaseResponseHeadersGuard::Client

unless ::Puma::HAS_NATIVE_IO_WAIT
  require "io/wait"
end

# used in various ssl test files, see test_puma_server_ssl.rb and
# test_puma_localhost_authority.rb
if Puma::HAS_SSL
  require 'puma/log_writer'
  class SSLLogWriterHelper < ::Puma::LogWriter
    attr_accessor :addr, :cert
    attr_reader :errors

    def error
      @errors&.last
    end

    def ssl_error(error, ssl_socket)
      (@errors ||= []) << error
      self.addr = ssl_socket.peeraddr.last rescue "<unknown>"
      self.cert = ssl_socket.peercert
    end
  end
end

# Either takes a string to do a get request against, or a tuple of [URI, HTTP] where
# HTTP is some kind of Net::HTTP request object (POST, HEAD, etc.)
def hit(uris)
  uris.map do |u|
    response =
      if u.kind_of? String
        Net::HTTP.get(URI.parse(u))
      else
        url = URI.parse(u[0])
        Net::HTTP.new(url.host, url.port).start {|h| h.request(u[1]) }
      end

    assert response, "Didn't get a response: #{u}"
    response
  end
end

module UniquePort
  # below is similar to `Addrinfo.bind`, but sets `REUSEADDR` off and
  # comments out `sock.ipv6only!`
  def self.call(host = '127.0.0.1')
    addr_info = Addrinfo.tcp host, 0
    sock = Socket.new addr_info.pfamily, :STREAM
    # sock.ipv6only! if addr_info.ipv6?
    sock.setsockopt :SOCKET, :REUSEADDR, 0
    sock.bind addr_info
    sock.local_address.ip_port
  ensure
    sock&.close unless sock&.closed?
  end
end

require "timeout"

module TimeoutPrepend
  TEST_CASE_TIMEOUT = ENV.fetch("TEST_CASE_TIMEOUT") do
    RUBY_ENGINE == "ruby" ? 45 : 60
  end.to_i

  # our own subclass so we never confuse different timeouts
  class TestTookTooLong < Timeout::Error
  end

  def capture_exceptions
    super do
      ::Timeout.timeout(TEST_CASE_TIMEOUT, TestTookTooLong) { yield }
    end
  end
end

Minitest::Test.prepend TimeoutPrepend

if ENV['CI']
  require 'minitest/retry'

  Minitest::Retry::GHA_STEP_SUMMARY_FILE = ENV['GITHUB_STEP_SUMMARY']

  Minitest::Retry.use!

  if Minitest::Retry::GHA_STEP_SUMMARY_FILE && ENV['GITHUB_ACTIONS'] == 'true'

    require_relative 'helpers/github_actions_summary'
    summary = GithubActionsSummary.new(Minitest::Retry::GHA_STEP_SUMMARY_FILE)

    Minitest::Retry.on_failure do |klass, test_name, result|
      full_method = "#{klass}##{test_name}"
      result_str = result.to_s.gsub(/#{full_method}:?\s*/, '').dup
      result_str.gsub!(/\A(Failure:|Error:)\s/, '\1 ')
      issue = result_str[/\A[^\n]+/]
      result_str.gsub!(issue, '')
      # shorten directory lists
      result_str.gsub! ENV['GITHUB_WORKSPACE'], 'puma'
      result_str.gsub! ENV['RUNNER_TOOL_CACHE'], ''
      # remove indent
      result_str.gsub!(/^ +/, '')
      str = "\n**#{full_method}**\n**#{issue}**\n```\n#{result_str.strip}\n```\n"
      retry_cntr = 0
      begin
        summary.append(str)
      rescue IOError, Errno::EBADF # can't write to file, retry once
        if retry_cntr == 0
          retry_cntr += 1
          sleep 0.2
          retry
        end
      end
    end
  end
end

module TestSkips

  HAS_FORK = ::Process.respond_to? :fork
  UNIX_SKT_EXIST = Object.const_defined?(:UNIXSocket) && !Puma::IS_WINDOWS

  MSG_FORK = "Kernel.fork isn't available on #{RUBY_ENGINE} on #{RUBY_PLATFORM}"
  MSG_UNIX = "UNIXSockets aren't available on the #{RUBY_PLATFORM} platform"
  MSG_AUNIX = "Abstract UNIXSockets aren't available on the #{RUBY_PLATFORM} platform"

  SIGNAL_LIST = Signal.list.keys.map(&:to_sym) - (Puma.windows? ? [:INT, :TERM] : [])

  JRUBY_HEAD = Puma::IS_JRUBY && RUBY_DESCRIPTION.include?('SNAPSHOT')

  DARWIN = RUBY_PLATFORM.include? 'darwin'

  TRUFFLE = RUBY_ENGINE == 'truffleruby'

  # usage: skip_unless_signal_exist? :USR2
  def skip_unless_signal_exist?(sig, bt: caller)
    signal = sig.to_s.delete_prefix('SIG').to_sym
    unless SIGNAL_LIST.include? signal
      skip "Signal #{signal} isn't available on the #{RUBY_PLATFORM} platform", bt
    end
  end

  # called with one or more params, like skip_if :jruby, :windows
  # optional suffix kwarg is appended to the skip message
  # optional suffix bt should generally not used
  def skip_if(*engs, suffix: '', bt: caller)
    skip_msg = nil
    engs.each do |eng|
      skip_msg = case eng
        when :linux       then "Skipped if Linux#{suffix}"       if Puma::IS_LINUX
        when :darwin      then "Skipped if darwin#{suffix}"      if Puma::IS_OSX
        when :jruby       then "Skipped if JRuby#{suffix}"       if Puma::IS_JRUBY
        when :truffleruby then "Skipped if TruffleRuby#{suffix}" if TRUFFLE
        when :windows     then "Skipped if Windows#{suffix}"     if Puma::IS_WINDOWS
        when :ci          then "Skipped if ENV['CI']#{suffix}"   if ENV['CI']
        when :no_bundler  then "Skipped w/o Bundler#{suffix}"    if !defined?(Bundler)
        when :ssl         then "Skipped if SSL is supported"     if Puma::HAS_SSL
        when :fork        then "Skipped if Kernel.fork exists"   if HAS_FORK
        when :unix        then "Skipped if UNIXSocket exists"    if Puma::HAS_UNIX_SOCKET
        when :aunix       then "Skipped if abstract UNIXSocket"  if Puma.abstract_unix_socket?
        when :rack3       then "Skipped if Rack 3.x"             if Rack.release >= '3'
        else nil
      end
      skip(skip_msg, bt) if skip_msg
    end
  end

  # called with only one param
  def skip_unless(eng, bt: caller)
    skip_msg = case eng
      when :linux   then "Skip unless Linux"            unless Puma::IS_LINUX
      when :darwin  then "Skip unless darwin"           unless Puma::IS_OSX
      when :jruby   then "Skip unless JRuby"            unless Puma::IS_JRUBY
      when :windows then "Skip unless Windows"          unless Puma::IS_WINDOWS
      when :mri     then "Skip unless MRI"              unless Puma::IS_MRI
      when :ssl     then "Skip unless SSL is supported" unless Puma::HAS_SSL
      when :fork    then MSG_FORK                       unless HAS_FORK
      when :unix    then MSG_UNIX                       unless Puma::HAS_UNIX_SOCKET
      when :aunix   then MSG_AUNIX                      unless Puma.abstract_unix_socket?
      when :rack3   then "Skipped unless Rack >= 3.x"   unless ::Rack.release >= '3'
      else false
    end
    skip skip_msg, bt if skip_msg
  end
end

Minitest.after_run do
  if ENV['PUMA_TEST_DEBUG']
    $debugging_info.sort!
    out = $debugging_info.join.strip
    unless out.empty?
      dash = "\u2500"
      wid = 91
      txt = " Debugging Info #{dash * 2}".rjust wid, dash
      if ENV['GITHUB_ACTIONS']
        puts "", "##[group]#{txt}", out, dash * wid, '', '::[endgroup]'
      else
        puts "", txt, out, dash * wid, ''
      end
    end
  end
end

module AggregatedResults
  def aggregated_results(io)
    is_github_actions = ENV['GITHUB_ACTIONS'] == 'true'
    filtered_results = results.dup

    if options[:verbose]
      skips = filtered_results.select(&:skipped?)
      unless skips.empty?
        dash = "\u2500"
        if is_github_actions
          puts "", "##[group]Skips:"
        else
          io.puts '', 'Skips:'
        end
        hsh = skips.group_by { |f| f.failures.first.error.message }
        hsh_s = {}
        hsh.each { |k, ary|
          hsh_s[k] = ary.map { |s|
            [s.source_location, s.klass, s.name]
          }.sort_by(&:first)
        }
        num = 0
        hsh_s = hsh_s.sort.to_h
        hsh_s.each { |k,v|
          io.puts " #{k} #{dash * 2}".rjust 90, dash
          hsh_1 = v.group_by { |i| i.first.first }
          hsh_1.each { |k1,v1|
            io.puts "  #{k1[/\/test\/(.*)/,1]}"
            v1.each { |item|
              num += 1
              io.puts format("    %3s %-5s #{item[1]} #{item[2]}", "#{num})", ":#{item[0][1]}")
            }
            puts ''
          }
        }
        puts '::[endgroup]' if is_github_actions
      end
    end

    filtered_results.reject!(&:skipped?)

    io.puts "Errors & Failures:" unless filtered_results.empty?

    filtered_results.each_with_index { |result, i|
      io.puts "\n%3d) %s" % [i+1, result]
    }
    io.puts
    io
  end
end
Minitest::SummaryReporter.prepend AggregatedResults

module TestTempFile
  require "tempfile"
  def tempfile_create(basename, data, mode: File::BINARY)
    fio = Tempfile.create(basename, mode: mode)
    fio.write data
    fio.flush
    fio.rewind
    @ios << fio if defined?(@ios)
    @ios_to_close << fio if defined?(@ios_to_close)
    fio
  end
end

class PumaTest < Minitest::Test # rubocop:disable Puma/TestsMustUsePumaTest
  include TestPuma::Assertions
  include TestSkips
  include TestTempFile

  prove_it!

  PROJECT_ROOT = File.dirname(__dir__)

  def teardown
    clean_tmp_paths if respond_to? :clean_tmp_paths
  end

  def full_name
    "#{self.class.name}##{name}"
  end

  def wait_until(message = "condition", timeout: 1, &block)
    flunk "Timed out after #{timeout}s waiting for #{message}" unless poll_until(timeout: timeout, &block)
  end

  def poll_until(timeout:)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return false if remaining <= 0

      sleep [remaining, 0.01].min
    end
    true
  end

  def with_temp_env(temp_env, del_env={}, &block)
    original_env = {}

    temp_env.transform_keys(&:to_s).each do |k, v|
      original_env[k], ENV[k] = ENV[k], v
    end

    del_env.transform_keys(&:to_s).each { |k, v| ENV[k] = v }

    yield
  ensure
    # Restore original values
    original_env.each { |k, v| ENV[k] = v }

    # Remove keys that were added via del_env
    del_env.transform_keys(&:to_s).each { |k, _| ENV.delete(k) }
  end
end

# Configures Minitest's parallel thread pool for I/O- and subprocess-bound
# integration tests. Unit-only runs stay at Etc.nprocessors; loading either
# `helpers/integration` or `helpers/black_box` scales the pool by
# IO_OVERSUBSCRIBE_FACTOR (capped at IO_MAX_THREADS, never below core count)
# unless MT_CPU / N is explicitly set or the runtime shouldn't oversubscribe.
module PumaTestParallelism
  IO_OVERSUBSCRIBE_FACTOR = 2
  IO_MAX_THREADS = 16

  module_function

  def io_thread_count(cpus: Etc.nprocessors, env: ENV, jruby: Puma::IS_JRUBY)
    return nil if env["MT_CPU"] || env["N"]
    return nil if env["PUMA_MEMCHECK"] || jruby

    scaled = [(cpus * IO_OVERSUBSCRIBE_FACTOR).ceil, IO_MAX_THREADS].min
    [scaled, cpus].max
  end

  def enable_io_oversubscription!
    target = io_thread_count
    return nil unless target && target > 1

    current = Minitest.parallel_executor&.size || 1
    return current if current >= target

    Minitest.parallel_executor = Minitest::Parallel::Executor.new(target)
    target
  end
end
