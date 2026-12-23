# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/integration"

class TestIntegrationSingle < TestIntegration
  parallelize_me!

  def workers ; 0 ; end

  def test_hot_restart_does_not_drop_connections_threads
    restart_does_not_drop_connections num_threads: 5, signal: :USR2
  end

  def test_hot_restart_does_not_drop_connections
    restart_does_not_drop_connections signal: :USR2,
      restarts: Puma::IS_WINDOWS ? 4 : 5
  end

  def test_usr2_restart
    skip_unless_signal_exist? :USR2
    _, new_reply = restart_server_and_listen("-q test/rackup/hello.ru")
    assert_equal "Hello World", new_reply
  end

  # It does not share environments between multiple generations, which would break Dotenv
  def test_usr2_restart_restores_environment
    # jruby has a bug where setting `nil` into the ENV or `delete` do not change the
    # next workers ENV
    skip_if :jruby
    skip_unless_signal_exist? :USR2

    initial_reply, new_reply = restart_server_and_listen("-q test/rackup/hello-env.ru")

    assert_includes initial_reply, "Hello RAND"
    assert_includes new_reply, "Hello RAND"
    refute_equal initial_reply, new_reply
  end

  def test_term_exit_code
    skip_unless_signal_exist? :TERM

    cli_server "test/rackup/hello.ru"
    _, status = stop_server

    status = status.exitstatus % 128 if ::Puma::IS_JRUBY
    assert_equal 15, status
  end

  def test_after_booted_and_after_stopped
    skip_unless_signal_exist? :TERM

    cli_server "-C test/config/event_after_booted_and_after_stopped.rb -C test/config/event_after_booted_exit.rb test/rackup/hello.ru",
      no_wait: true

    assert wait_for_server_to_include('after_booted called')
    assert wait_for_server_to_include('after_stopped called')

    wait_server 15
  end

  def test_term_suppress
    skip_unless_signal_exist? :TERM

    cli_server "-C test/config/suppress_exception.rb test/rackup/hello.ru"
    _, status = stop_server

    assert_equal 0, status
  end

  def test_rack_url_scheme_default
    skip_unless_signal_exist? :TERM

    cli_server("test/rackup/url_scheme.ru")

    reply = read_body(connect)
    stop_server

    assert_match("http", reply)
  end

  def test_conf_is_loaded_before_passing_it_to_binder
    skip_unless_signal_exist? :TERM

    cli_server("-C test/config/rack_url_scheme.rb test/rackup/url_scheme.ru")

    reply = read_body(connect)
    stop_server

    assert_match("https", reply)
  end

  def test_prefer_rackup_file_specified_by_cli
    skip_unless_signal_exist? :TERM

    cli_server "-C test/config/with_rackup_from_dsl.rb test/rackup/hello.ru"
    reply = read_body(connect)
    stop_server

    assert_match("Hello World", reply)
  end

  def test_term_not_accepts_new_connections
    skip_unless_signal_exist? :TERM

    TCPServer.open(HOST, 0) do |gate|
      cli_server 'test/rackup/request_gate.ru', env: { 'GATE_PORT' => gate.addr[1].to_s }
      first = connect('held')
      assert gate.wait_readable(LOG_TIMEOUT), 'request did not enter the app'
      release = gate.accept
      begin
        Process.kill :TERM, @pid
        wait_for_server_to_include 'Gracefully stopping'
        # Single#stop_blocked logs before @server.stop wakes the accept loop
        # and closes @binder, so wait until the listening socket actually
        # refuses new connections while `first` is still held in the app.
        refused = poll_until(timeout: RESP_READ_TIMEOUT) do
          begin
            TCPSocket.new(HOST, bind_port).close
            false
          rescue Errno::ECONNREFUSED
            true
          rescue Errno::ECONNRESET, Errno::ECONNABORTED
            false
          end
        end
        assert refused, 'server continued accepting new connections after SIGTERM'
      ensure
        release.close
      end
      assert_equal @pid.to_s, read_body(first)
    end

    wait_server 15
  end

  def test_int_refuse
    skip_unless_signal_exist? :INT

    cli_server 'test/rackup/hello.ru'
    begin
      sock = TCPSocket.new(HOST, @bind_port)
      sock.close
    rescue => ex
      fail("Port didn't open properly: #{ex.message}")
    end

    Process.kill :INT, @pid
    wait_server

    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new(HOST, @bind_port) }
  end

  # uses `:PWR` for linux, `:INFO` for mac
  def test_thread_log
    thread_log
  end

  def test_write_to_log
    skip_unless_signal_exist? :TERM

    Dir.mktmpdir("puma_write_to_log_") do |dir|
      stdout_log = File.join(dir, "stdout.log")
      pidfile = File.join(dir, "puma.pid")
      config = <<~RUBY
        log_requests
        stdout_redirect #{stdout_log.inspect}
        pidfile #{pidfile.inspect}
      RUBY

      cli_server "test/rackup/hello.ru", config: config
      assert poll_until(timeout: 5) { File.exist?(stdout_log) && File.read(stdout_log).include?("puma startup") }

      read_body connect
      stop_server

      assert_match(%r!GET / HTTP/1\.1!, File.read(stdout_log))
    end
  end

  def test_puma_started_log_writing
    skip_unless_signal_exist? :TERM

    Dir.mktmpdir("puma_started_log_") do |dir|
      stdout_log = File.join(dir, "stdout.log")
      pidfile = File.join(dir, "puma.pid")
      config_path = File.join(dir, "puma.rb")
      File.write(config_path, <<~RUBY)
        log_requests
        stdout_redirect #{stdout_log.inspect}
        pidfile #{pidfile.inspect}
      RUBY

      cli_server "-C #{config_path} test/rackup/hello.ru"
      assert poll_until(timeout: 5) { File.exist?(stdout_log) && File.read(stdout_log).include?("puma startup") }

      read_body connect
      out, status = Open3.capture2(Gem.ruby, "-Ilib", "bin/pumactl", "-F", config_path, "status")
      stop_server

      assert status.success?
      assert_equal "Puma is started\n", out
      assert_match(%r!GET / HTTP/1\.1!, File.read(stdout_log))
      refute File.file?(pidfile)
    end
  end

  def test_puma_started_log_writing_with_custom_logging
    skip_unless_signal_exist? :TERM

    Dir.mktmpdir("puma_custom_log_") do |dir|
      stdout_log = File.join(dir, "stdout.log")
      pidfile = File.join(dir, "puma.pid")
      config_path = File.join(dir, "puma.rb")
      File.write(config_path, <<~RUBY)
        stdout_redirect #{stdout_log.inspect}
        pidfile #{pidfile.inspect}

        class ::TestCustomLogger
          def initialize(output = STDOUT)
            @output = output
          end

          def write(msg)
            @output.puts "Custom logging: " + msg
            @output.flush
          end
        end

        log_requests
        custom_logger ::TestCustomLogger.new(STDOUT)
      RUBY

      cli_server "-C #{config_path} test/rackup/hello.ru"
      assert poll_until(timeout: 5) { File.exist?(stdout_log) && File.read(stdout_log).include?("puma startup") }

      read_body connect
      out, status = Open3.capture2(Gem.ruby, "-Ilib", "bin/pumactl", "-F", config_path, "status")
      stop_server

      assert status.success?
      assert_equal "Puma is started\n", out
      assert_match(%r!Custom logging: 127\.0\.0\.1.*GET / HTTP/1\.1!, File.read(stdout_log))
      refute File.file?(pidfile)
    end
  end

  def test_application_logs_are_flushed_on_write
    cli_server "#{set_pumactl_args} test/rackup/write_to_stdout.ru"

    read_body connect

    cli_pumactl 'stop'

    assert wait_for_server_to_include("hello\n")
    assert wait_for_server_to_include("Goodbye!")

    wait_server
  end

  # listener is closed 'externally' while Puma is in the IO.select statement
  def test_closed_listener
    skip_unless_signal_exist? :TERM

    cli_server "test/rackup/close_listeners.ru", merge_err: true
    connection = fast_connect

    begin
      read_body connection
    rescue EOFError
    end

    begin
      Timeout.timeout(5) do
        begin
          Process.kill :SIGTERM, @pid
        rescue Errno::ESRCH
        end
        begin
          Process.wait2 @pid
        rescue Errno::ECHILD
        end
      end
    rescue Timeout::Error
      Process.kill :SIGKILL, @pid
      assert false, "Process froze"
    end
    assert true
  end

  def test_puma_debug_loaded_exts
    cli_server "#{set_pumactl_args} test/rackup/hello.ru", puma_debug: true

    assert wait_for_server_to_include('Loaded Extensions:')

    cli_pumactl 'stop'
    assert wait_for_server_to_include('Goodbye!')
    wait_server
  end

  def test_idle_timeout
    cli_server "test/rackup/hello.ru", config: "idle_timeout 1\n" \
      "#{set_pumactl_config}"

    connect

    wait_for_server_to_include "- Idle timeout reached"
    wait_server

    assert_raises Errno::ECONNREFUSED, "Connection refused" do
      connect
    end
  end

  def test_pre_existing_unix_after_idle_timeout
    skip_unless :unix

    File.binwrite bind_path, 'pre existing'

    cli_server "-q test/rackup/hello.ru", unix: :unix, config: "idle_timeout 1"

    sock = connection = connect(nil, unix: true)
    read_body(connection)

    wait_server

    assert sock.wait_readable(1), 'Unexpected timeout'
    assert_raises Puma.jruby? ? IOError : Errno::ECONNREFUSED, "Connection refused" do
      connection = connect(nil, unix: true)
    end

    assert File.exist?(@bind_path)
  ensure
    if UNIX_SKT_EXIST
      File.unlink @bind_path if File.exist? @bind_path
    end
  end
end
