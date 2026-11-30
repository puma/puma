# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/integration"
require "puma/sd_notify"

class TestPluginSystemd < TestIntegration
  parallelize_me! if ::Puma::IS_MRI

  THREAD_LOG = TRUFFLE ? "{ 0/16 threads, 16 available, 0 backlog }" :
    "{ 0/5 threads, 5 available, 0 backlog }"

  def setup
    skip_unless :linux
    skip_if :jruby

    super

    @sockaddr = tmp_path '.systemd'
    @socket = Socket.new(:UNIX, :DGRAM, 0)
    @socket.bind Addrinfo.unix(@sockaddr)
    @env = { "NOTIFY_SOCKET" => @sockaddr }
    @messages = []
  end

  def teardown
    return if skipped?
    @socket&.close
    @socket = nil
    super
  end

  def test_systemd_notify_usr1_phased_restart_cluster
    skip_unless :fork
    assert_restarts_with_systemd :USR1
  end

  def test_systemd_notify_usr2_hot_restart_cluster
    skip_unless :fork
    assert_restarts_with_systemd :USR2
  end

  def test_systemd_notify_usr2_hot_restart_single
    assert_restarts_with_systemd :USR2, workers: 0
  end

  def test_systemd_watchdog
    wd_env = @env.merge({"WATCHDOG_USEC" => "1_000_000"})
    cli_server "test/rackup/hello.ru", env: wd_env
    assert_message "READY=1"

    assert_message "WATCHDOG=1"

    stop_server
    assert_message "STOPPING=1"
  end

  def test_systemd_watchdog_sends_immediate_ping_after_ready
    # the watchdog loop pings every WATCHDOG_USEC/2, so a 60 second interval
    # rules the periodic loop out as the source of this WATCHDOG=1
    wd_env = @env.merge({"WATCHDOG_USEC" => "60_000_000"})
    cli_server "test/rackup/hello.ru", env: wd_env

    assert_message "READY=1"
    assert_message "WATCHDOG=1"

    stop_server
    assert_message "STOPPING=1"
  end

  def test_systemd_notify
    cli_server "test/rackup/hello.ru", env: @env
    assert_message "READY=1"

    assert_message "STATUS=Puma #{Puma::Const::VERSION}: worker: #{THREAD_LOG}"

    stop_server
    assert_message "STOPPING=1"
  end

  def test_systemd_extend_timeout_notify
    notify_env = @env.merge({"PUMA_EXTEND_TIMEOUT_SEC" => "0.3"})
    cli_server "test/rackup/boot_delay.ru", env: notify_env
    assert_message "EXTEND_TIMEOUT_USEC=300000"
    assert_message "EXTEND_TIMEOUT_USEC=300000"

    assert_message "READY=1"

    assert_message "STATUS=Puma #{Puma::Const::VERSION}: worker: #{THREAD_LOG}"

    stop_server
    assert_message "STOPPING=1"
  end

  def test_systemd_extend_timeout_max
    notify_env = @env.merge({
      "PUMA_EXTEND_TIMEOUT_SEC" => "0.3",
      "PUMA_EXTEND_TIMEOUT_MAX_SEC" => "0.2"
    })
    cli_server "test/rackup/boot_delay.ru", env: notify_env

    extensions = extend_timeout_usecs_until_ready
    refute_empty extensions
    assert_operator extensions.size, :<=, 2
    extensions.each { |usec| assert_operator usec, :<=, 200_000 }

    stop_server
    assert_message "STOPPING=1"
  end

  def test_systemd_cluster_notify
    skip_unless :fork
    cli_server "-w2 test/rackup/hello.ru", env: @env
    assert_message "READY=1"

    assert_message(
      "STATUS=Puma #{Puma::Const::VERSION}: cluster: 2/2, worker_status: [#{THREAD_LOG},#{THREAD_LOG}]")

    stop_server
    assert_message "STOPPING=1"
  end

  private

  def extend_timeout_usecs_until_ready
    usecs = []
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + LOG_TIMEOUT

    loop do
      while (msg = @messages.shift)
        return usecs if msg == "READY=1"
        usecs << Integer(msg.delete_prefix("EXTEND_TIMEOUT_USEC=")) if msg.start_with?("EXTEND_TIMEOUT_USEC=")
      end
      wait = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      flunk "READY=1 not received" if wait <= 0 || !@socket.wait_readable(wait)
      @messages.concat @socket.sysread(512).split("\n")
    end
  end

  def assert_restarts_with_systemd(signal, workers: 2)
    skip_unless(:fork) unless workers.zero?
    cli_server "test/rackup/hello.ru", env: @env, config: <<~CONFIG
      workers #{workers}
      #{"preload_app! false" if signal == :USR1}
    CONFIG
    get_worker_pids(0, workers) if workers == 2
    assert_message 'READY=1'

    phase_ary = signal == :USR1 ? [1,2] : [0,0]

    Process.kill signal, @pid
    get_worker_pids(phase_ary[0], workers) if workers == 2
    assert_message 'RELOADING=1'
    assert_message 'READY=1'

    Process.kill signal, @pid
    get_worker_pids(phase_ary[1], workers) if workers == 2
    assert_message 'RELOADING=1'
    assert_message 'READY=1'

    stop_server
    assert_message 'STOPPING=1'
  end

  # Read whole datagrams, since a single datagram may carry several
  # newline-separated messages, eg "READY=1\nWATCHDOG=1". Reading fewer bytes
  # than the datagram holds discards the remainder.
  def assert_message(msg)
    drop_status = !msg.start_with?('STATUS=')
    drop_extend = !msg.start_with?('EXTEND_TIMEOUT_USEC=')
    # a hot restart execs the process, so allow it the same time to report as
    # the wait_for_server_to_* helpers allow a boot
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + LOG_TIMEOUT

    loop do
      # the plugin's status loop interleaves STATUS= messages every second
      @messages.shift while drop_status && @messages.first&.start_with?('STATUS=')
      @messages.shift while drop_extend && @messages.first&.start_with?('EXTEND_TIMEOUT_USEC=')
      break if @messages.any?
      wait = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      break if wait <= 0
      break unless @socket.wait_readable wait
      @messages.concat @socket.sysread(512).split("\n")
    end

    assert_equal msg, @messages.shift
  end
end

class TestSdNotify < PumaTest
  def test_extend_timeout_usec_reads_seconds
    with_env("PUMA_EXTEND_TIMEOUT_SEC" => "30") do
      assert_equal 30_000_000, Puma::SdNotify.extend_timeout_usec
    end

    with_env("PUMA_EXTEND_TIMEOUT_SEC" => "0.5") do
      assert_equal 500_000, Puma::SdNotify.extend_timeout_usec
    end
  end

  def test_extend_timeout_usec_defaults_to_zero
    with_env("PUMA_EXTEND_TIMEOUT_SEC" => nil) do
      assert_equal 0, Puma::SdNotify.extend_timeout_usec
    end
  end

  def test_extend_timeout_usec_invalid
    %w[nope 30s -5 0 NaN].each do |value|
      with_env("PUMA_EXTEND_TIMEOUT_SEC" => value) do
        assert_equal 0, Puma::SdNotify.extend_timeout_usec, value
      end
    end
  end

  def test_extend_timeout_max_usec
    with_env("PUMA_EXTEND_TIMEOUT_MAX_SEC" => "600") do
      assert_equal 600_000_000, Puma::SdNotify.extend_timeout_max_usec
    end

    with_env("PUMA_EXTEND_TIMEOUT_MAX_SEC" => nil) do
      assert_equal 0, Puma::SdNotify.extend_timeout_max_usec
    end
  end

  def test_extend_timeout_predicate
    with_env("PUMA_EXTEND_TIMEOUT_SEC" => "90") do
      assert Puma::SdNotify.extend_timeout?
    end

    with_env("PUMA_EXTEND_TIMEOUT_SEC" => nil) do
      refute Puma::SdNotify.extend_timeout?
    end
  end

  private

  def with_env(values)
    original = {}

    values.each do |key, value|
      original[key] = ENV.key?(key) ? ENV[key] : :__undefined__

      if value.nil?
        ENV.delete(key)
      else
        ENV[key] = value
      end
    end

    yield
  ensure
    original.each do |key, value|
      if value == :__undefined__
        ENV.delete(key)
      else
        ENV[key] = value
      end
    end
  end
end
