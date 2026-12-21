# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/integration"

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

  def test_systemd_extend_timeout_until_ready
    boot_gated_server({"PUMA_EXTEND_TIMEOUT_SEC" => "0.2"})

    3.times { assert_equal "EXTEND_TIMEOUT_USEC=200000", next_message }
    open_boot_gate

    assert_equal "READY=1", next_message_except_extend
    refute_message_within 0.5, /\AEXTEND_TIMEOUT_USEC=/

    stop_server
    assert_message "STOPPING=1"
  end

  def test_systemd_extend_timeout_max
    boot_gated_server({"PUMA_EXTEND_TIMEOUT_SEC" => "0.2", "PUMA_EXTEND_TIMEOUT_MAX_SEC" => "0.5"})

    extensions = []
    while (msg = next_message(1))
      extensions << Integer(msg.delete_prefix("EXTEND_TIMEOUT_USEC="))
    end

    assert_equal 200_000, extensions.first
    assert_operator extensions.last, :<, 200_000
    assert_operator extensions.size, :<=, 6
    extensions.each { |usec| assert_includes 1..200_000, usec }

    open_boot_gate
    assert_message "READY=1"
  end

  def test_systemd_extend_timeout_stops_when_stopped
    boot_gated_server({"PUMA_EXTEND_TIMEOUT_SEC" => "0.2"}, config: "raise_exception_on_sigterm false")

    assert_equal "EXTEND_TIMEOUT_USEC=200000", next_message
    Process.kill :TERM, @pid
    assert_equal "STOPPING=1", next_message_except_extend
    refute_message_within 0.5, /\AEXTEND_TIMEOUT_USEC=/

    open_boot_gate
    assert_message "READY=1"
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

  def boot_gated_server(env, config: nil)
    @boot_gate = "#{tmp_path}.gate"
    cli_server "test/rackup/boot_gate.ru", config: config, no_wait: true,
      env: @env.merge("BOOT_GATE" => @boot_gate, **env)
    wait_for_server_to_include 'Puma starting in single mode'
  end

  def open_boot_gate
    File.write @boot_gate, ""
  end

  def next_message_except_extend
    loop do
      msg = next_message or flunk("no notification received")
      return msg unless msg.start_with?("EXTEND_TIMEOUT_USEC=")
    end
  end

  def refute_message_within(seconds, pattern)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    while (wait = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)) > 0
      msg = next_message(wait)
      refute_match pattern, msg if msg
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
  # A hot restart execs the process, so the default timeout allows it the same
  # time to report as the wait_for_server_to_* helpers allow a boot.
  def next_message(timeout = LOG_TIMEOUT, drop_status: true)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout

    loop do
      # the plugin's status loop interleaves STATUS= messages every second
      @messages.shift while drop_status && @messages.first&.start_with?('STATUS=')
      break if @messages.any?
      wait = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      break if wait <= 0
      break unless @socket.wait_readable wait
      @messages.concat @socket.sysread(512).split("\n")
    end

    @messages.shift
  end

  def assert_message(msg)
    assert_equal msg, next_message(drop_status: !msg.start_with?('STATUS='))
  end
end

class TestPluginSystemdUnit < PumaTest
  def setup
    require "puma/plugin"
    require "puma/events"
    require "puma/sd_notify"
    @plugin = Puma::Plugins.find("systemd").new
    @plugin.define_singleton_method(:in_background){}
    @events = Puma::Events.new
    @logs = []
    @log_threads = []
    log_writer = Object.new
    logs = @logs
    log_threads = @log_threads
    log_writer.define_singleton_method(:log) do |msg|
      logs << msg
      log_threads << Thread.current
    end
    @launcher = Struct.new(:log_writer, :events).new(log_writer, @events)
  end

  def teardown
    @plugin.send(:stop_extending)
    super
  end

  def test_extend_timeout_notify_error_does_not_prevent_ready
    ready_called = false
    extend_called = Queue.new

    with_temp_env("PUMA_EXTEND_TIMEOUT_SEC" => "10") do
      Puma::SdNotify.stub(:extend_timeout, ->(_usec) {
        extend_called << true
        raise Puma::SdNotify::NotifyError, "socket error"
      }) do
        Puma::SdNotify.stub(:ready, -> { ready_called = true }) do
          @plugin.start(@launcher)
          extend_called.pop
          @events.fire_after_booted!
        end
      end
    end

    assert ready_called, "expected Puma::SdNotify.ready to be called even after NotifyError"
  end

  def test_stop_extending_wakes_sleeping_thread_promptly
    extend_called = Queue.new
    ready_called = false

    with_temp_env("PUMA_EXTEND_TIMEOUT_SEC" => "60") do
      Puma::SdNotify.stub(:extend_timeout, ->(_usec) { extend_called << true }) do
        Puma::SdNotify.stub(:ready, -> { ready_called = true }) do
          @plugin.start(@launcher)
          extend_called.pop

          start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @events.fire_after_booted!
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time

          assert_operator elapsed, :<, 2.0, "expected stop_extending to wake sleeping thread immediately"
        end
      end
    end

    assert ready_called
  end

  def test_extend_timeout_logs_on_caller_thread_before_spawning
    caller_thread = Thread.current

    with_temp_env("PUMA_EXTEND_TIMEOUT_SEC" => "60") do
      Puma::SdNotify.stub(:extend_timeout, ->(_usec){}) do
        @plugin.start(@launcher)
        @plugin.send(:stop_extending)
      end
    end

    idx = @logs.index { |m| m.include?("Extending systemd startup timeout") }
    assert idx, "expected startup timeout extension log message"
    assert_equal caller_thread, @log_threads[idx],
      "expected startup timeout log to run on caller thread before spawning background thread"
  end

  def test_background_loops_survive_notify_errors
    loops = []
    sleeps = []
    @plugin.define_singleton_method(:in_background) { |&blk| loops << blk }
    @plugin.define_singleton_method(:sleep) { |seconds| sleeps << seconds }
    @plugin.define_singleton_method(:status) { "ok" }

    with_temp_env("WATCHDOG_USEC" => "1000000", "WATCHDOG_PID" => nil) { @plugin.start(@launcher) }
    assert_equal 2, loops.size

    [[:watchdog, 0.5], [:status, 1.0]].zip(loops) do |(name, interval), blk|
      @logs.clear
      sleeps.clear
      calls = 0
      notify = ->(*) {
        calls += 1
        raise Puma::SdNotify::NotifyError, "Errno::EMFILE: Too many open files" if calls <= 2
        throw :recovered if calls == 4
      }

      Puma::SdNotify.stub(name, notify) { catch(:recovered, &blk) }

      # retry sooner after a failure, then return to the normal interval
      assert_equal [interval, interval / 5, interval / 5, interval], sleeps
      assert_equal 1, @logs.grep(/failed: Errno::EMFILE/).size, "expected one log line per outage"
    end
  end
end
