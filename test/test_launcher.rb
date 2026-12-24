# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/tmp_path"

require "puma/binder"
require "puma/configuration"
require 'puma/log_writer'

# Intermittent failures & errors when run parallel in GHA, local use may run fine.
class TestLauncher < PumaTest
  include TmpPath

  def test_prints_thread_traces
    create_launcher.thread_status do |name, _backtrace|
      assert_match "Thread: TID", name
    end
  end

  def test_pid_file
    pid_path = tmp_path('.pid')

    conf = Puma::Configuration.new do |c|
      c.pidfile pid_path
    end

    create_launcher(conf).write_state

    assert_equal File.read(pid_path).strip.to_i, Process.pid
  ensure
    File.unlink pid_path
  end

  def test_state_permission_0640
    state_path = nil
    skip_if :windows # only 0644 ?

    state_path = tmp_path('.state')
    state_permission = 0640

    conf = Puma::Configuration.new do |c|
      c.state_path state_path
      c.state_permission state_permission
    end

    create_launcher(conf).write_state

    assert_equal state_permission.to_s(8), File.stat(state_path).mode.to_s(8)[-3..-1]
  ensure
    File.unlink(state_path) if state_path
  end

  def test_state_permission_existing_file
    state_path = nil
    skip_if :windows

    state_path = tmp_path('.state')
    File.write(state_path, "---\npid: 1\n")
    File.chmod(0o644, state_path)

    conf = Puma::Configuration.new do |c|
      c.state_path state_path
      c.state_permission 0o600
    end

    create_launcher(conf).write_state

    assert_equal 0o600, File.stat(state_path).mode & 0o777
  ensure
    File.unlink(state_path) if state_path && File.exist?(state_path)
  end

  def test_state_permission_octal_string
    state_path = nil
    skip_if :windows

    state_path = tmp_path('.state')

    conf = Puma::Configuration.new do |c|
      c.state_path state_path
      c.state_permission '0640'
    end

    create_launcher(conf).write_state

    assert_equal 0o640, File.stat(state_path).mode & 0o777
  ensure
    File.unlink(state_path) if state_path && File.exist?(state_path)
  end

  def test_state_permission_invalid_raises
    assert_raises(ArgumentError) do
      Puma::Configuration.new do |c|
        c.state_permission 600
      end
    end
  end

  def test_state_permission_nil
    state_path = tmp_path('.state')

    conf = Puma::Configuration.new do |c|
      c.state_path state_path
      c.state_permission nil
    end

    create_launcher(conf).write_state

    assert File.exist?(state_path)
  ensure
    File.unlink state_path
  end

  def test_no_state_permission
    state_path = tmp_path('.state')

    conf = Puma::Configuration.new do |c|
      c.state_path state_path
    end

    create_launcher(conf).write_state

    assert File.exist?(state_path)
  ensure
    File.unlink state_path
  end

  def test_puma_stats
    conf = Puma::Configuration.new do |c|
      c.app -> {[200, {}, ['']]}
    end
    launcher = create_launcher(conf)
    launcher.events.after_booted { launcher.stop }
    launcher.stats # Ensure `stats` method return without errors before run
    launcher.run
    Puma::Server::STAT_METHODS.each do |stat|
      assert_includes launcher.stats, stat
    end
  end

  def test_log_config_enabled
    env = {'PUMA_LOG_CONFIG' => '1'}

    launcher = create_launcher env: env

    log = launcher.log_writer.stdout.string

    # the below confirms an exact match, allowing for line order differences
    launcher.config.final_options.each do |config_key, value|
      line = "- #{config_key}: #{value}\n"
      assert_includes log, line
      log.sub! line, ''
    end
    assert_equal 'Configuration:', log.strip
  end

  def test_log_config_redacts_secrets
    bind = 'ssl://127.0.0.1:9292?key_password_command=echo%20secret'
    control = 'ssl://127.0.0.1:9293?keystore-pass=secret&truststore-pass=secret'
    conf = Puma::Configuration.new(binds: [bind], store: ['secret-key'],
      control_url: control, control_auth_token: 'secret-token', control_data_token: 'secret-data')

    launcher = create_launcher(conf, env: { 'PUMA_LOG_CONFIG' => '1' })
    log = launcher.log_writer.stdout.string

    refute_includes log, 'secret'
    assert_includes log, '- binds: ["ssl://127.0.0.1:9292"'
    assert_includes log, '- control_url: ssl://127.0.0.1:9293'
    assert_includes launcher.options[:binds], bind
    assert_equal ['secret-key'], launcher.options[:store]
  end

  def test_log_config_disabled
    refute_match(/Configuration:/, create_launcher.log_writer.stdout.string)
  end

  def test_accepts_already_clamped_config
    conf = Puma::Configuration.new
    conf.clamp

    launcher = nil
    _, err = capture_io { launcher = create_launcher(conf) }

    assert_equal "", err
    assert_same conf, launcher.config
  end

  # The kernel ignores default-action signals sent to PID 1 (containers),
  # so an unhandled SIGTERM is converted to exit 143 in an at_exit hook
  # while still letting rescue blocks and app at_exit hooks see SignalException.
  def test_pid_1_sigterm_at_exit_converts_to_143
    skip_unless :unix

    lib = File.expand_path("../lib", __dir__)
    script = <<~RUBY
      require "puma"
      require "puma/configuration"
      require "puma/launcher"
      require "puma/log_writer"

      at_exit { puts "after_puma:\#{$!.class}:\#{$!.respond_to?(:status) ? $!.status : $!.signm}" }

      Process.define_singleton_method(:pid) { 1 }
      launcher = Puma::Launcher.new(Puma::Configuration.new, log_writer: Puma::LogWriter.strings)
      launcher.send(:setup_signals, false)

      at_exit { puts "app_hook:\#{$!.class}:\#{$!.signm}" }
      raise SignalException, "SIGTERM"
    RUBY

    output = IO.popen([RbConfig.ruby, "-I#{lib}", "-e", script], err: [:child, :out], &:read)
    assert_includes output, "app_hook:SignalException:SIGTERM"
    assert_includes output, "after_puma:SystemExit:143"
  end

  def test_pid_1_sigterm_at_exit_preserves_rescue_and_forked_workers
    skip_unless :unix

    lib = File.expand_path("../lib", __dir__)
    rescued_script = <<~RUBY
      require "puma"
      require "puma/configuration"
      require "puma/launcher"
      require "puma/log_writer"

      Process.define_singleton_method(:pid) { 1 }
      launcher = Puma::Launcher.new(Puma::Configuration.new, log_writer: Puma::LogWriter.strings)
      launcher.send(:setup_signals, false)

      begin
        raise SignalException, "SIGTERM"
      rescue SignalException => e
        puts "rescued:\#{e.signm}"
      end
    RUBY

    output = IO.popen([RbConfig.ruby, "-I#{lib}", "-e", rescued_script], err: [:child, :out], &:read)
    assert_equal 0, $?.exitstatus, "Expected exit 0, got #{$?.inspect}. Output: #{output}"
    assert_includes output, "rescued:SIGTERM"

    forked_script = <<~RUBY
      require "puma"
      require "puma/configuration"
      require "puma/launcher"
      require "puma/log_writer"

      at_exit { puts "after_puma:\#{$!.class}" }

      fake_pid = 1
      Process.define_singleton_method(:pid) { fake_pid }
      launcher = Puma::Launcher.new(Puma::Configuration.new, log_writer: Puma::LogWriter.strings)
      launcher.send(:setup_signals, false)

      fake_pid = 2
      raise SignalException, "SIGTERM"
    RUBY

    output = IO.popen([RbConfig.ruby, "-I#{lib}", "-e", forked_script], err: [:child, :out], &:read)
    assert_includes output, "after_puma:SignalException"
    assert_equal Signal.list["TERM"], $?.termsig, "Expected signal death for non-PID-1 worker, got #{$?.inspect}" unless Puma.jruby?
  end

  def test_fire_after_stopped
    conf = Puma::Configuration.new do |c|
      c.app -> {[200, {}, ['']]}
    end

    is_stopped = nil

    launcher = create_launcher(conf)
    launcher.events.after_booted { launcher.stop }
    launcher.events.after_stopped { is_stopped = true }

    launcher.run
    assert is_stopped, "after_stopped not called"
  end

  def test_after_stopped_fires_after_requests_drain
    events = []
    runner = Object.new
    runner.define_singleton_method(:stop_blocked) { events << :requests_drained }
    launcher = create_launcher
    launcher.instance_variable_set(:@runner, runner)
    launcher.events.after_stopped { events << :after_stopped }

    launcher.send(:do_graceful_stop)

    assert_equal [:requests_drained, :after_stopped], events
  end

  def test_control_server_uses_activated_socket
    skip_unless :unix

    port = UniquePort.call
    ctl_url = "tcp://127.0.0.1:#{port}"
    ctl_socket = Addrinfo.tcp("127.0.0.1", port).listen
    ctl_socket.autoclose = false
    conf = Puma::Configuration.new do |c|
      c.app ->(_env) { [200, {}, ['ok']] }
      c.activate_control_app ctl_url, auth_token: 'none'
      c.bind_to_activated_sockets
    end
    log_writer = Puma::LogWriter.strings
    env = { 'LISTEN_FDS' => '1', 'LISTEN_PID' => Process.pid.to_s }

    binder_new = Puma::Binder.method(:new)
    activated_binder = ->(*args) do
      binder_new.call(*args).tap { |b| b.define_singleton_method(:socket_activation_fd) { |_| ctl_socket.fileno } }
    end
    launcher = Puma::Binder.stub(:new, activated_binder) { create_launcher(conf, log_writer, env: env) }
    launcher.binder.parse conf.options[:binds]
    runner = Puma::Single.new(launcher)
    runner.start_control

    client = TCPSocket.new "127.0.0.1", port
    client.write "GET /stats HTTP/1.0\r\n\r\n"

    assert_match(/\AHTTP\/1\.0 200 OK/, client.read)
    assert_includes log_writer.stdout.string, "* Activated #{ctl_url}"
    refute_includes log_writer.stdout.string, "Closing unused activated socket"
  ensure
    client&.close
    runner&.stop_control
    launcher&.binder&.close_listeners
  end

  def test_control_server_unix_umask_option
    skip_unless :unix

    sock_path = tmp_path('.sock')
    conf = Puma::Configuration.new do |c|
      c.app ->(_env) { [200, {}, ['ok']] }
      c.activate_control_app "unix://#{sock_path}", auth_token: 'none', umask: 0077
    end

    launcher = create_launcher(conf)
    runner = Puma::Single.new(launcher)
    runner.start_control

    assert_equal 0o700, File.stat(sock_path).mode & 0o777
  ensure
    runner&.stop_control
    runner&.close_control_listeners
    File.unlink(sock_path) if sock_path && File.exist?(sock_path)
  end

  def test_control_server_unix_umask_option_with_query_params
    skip_unless :unix

    sock_path = tmp_path('.sock')
    conf = Puma::Configuration.new do |c|
      c.app ->(_env) { [200, {}, ['ok']] }
      c.activate_control_app "unix://#{sock_path}?backlog=16", auth_token: 'none', umask: 0077
    end

    launcher = create_launcher(conf)
    runner = Puma::Single.new(launcher)
    runner.start_control

    assert_equal 0o700, File.stat(sock_path).mode & 0o777
  ensure
    runner&.stop_control
    runner&.close_control_listeners
    File.unlink(sock_path) if sock_path && File.exist?(sock_path)
  end

  def test_control_server_unix_umask_url_param_takes_precedence
    skip_unless :unix

    sock_path = tmp_path('.sock')
    conf = Puma::Configuration.new do |c|
      c.app ->(_env) { [200, {}, ['ok']] }
      c.activate_control_app "unix://#{sock_path}?umask=0022", auth_token: 'none', umask: 0077
    end

    launcher = create_launcher(conf)
    runner = Puma::Single.new(launcher)
    runner.start_control

    assert_equal 0o755, File.stat(sock_path).mode & 0o777
  ensure
    runner&.stop_control
    runner&.close_control_listeners
    File.unlink(sock_path) if sock_path && File.exist?(sock_path)
  end

  def test_warn_unsupported_rack
    require 'rack'
    launcher = create_launcher
    runner = Puma::Single.new(launcher)

    ::Rack.stub(:release, '2.2.9') do
      _, err = capture_io { runner.warn_unsupported_rack }
      assert_match(/Rack 2\.2\.9 is deprecated and will not be supported in Puma v9/, err)

      # Only warns once per runner instance
      _, err_again = capture_io { runner.warn_unsupported_rack }
      assert_empty err_again
    end

    runner_30 = Puma::Single.new(launcher)
    ::Rack.stub(:release, '3.0.11') do
      _, err = capture_io { runner_30.warn_unsupported_rack }
      assert_match(/Rack 3\.0\.11 is deprecated and will not be supported in Puma v9/, err)
    end

    runner_31 = Puma::Single.new(launcher)
    ::Rack.stub(:release, '3.1.0') do
      _, err = capture_io { runner_31.warn_unsupported_rack }
      assert_empty err
    end
  end

  private

  def create_launcher(config = Puma::Configuration.new, lw = Puma::LogWriter.strings, **kw)
    config.configure do |c|
      c.bind "tcp://127.0.0.1:#{UniquePort.call}"
    end
    Puma::Launcher.new(config, log_writer: lw, **kw)
  end
end
