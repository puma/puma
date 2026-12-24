# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/ssl"

require 'pathname'
require 'puma/control_cli'

class TestPumaControlCli < PumaTest
  include SSLHelper

  def setup
    # use a pipe to get info across thread boundary
    @wait, @ready = IO.pipe
  end

  def wait_booted(log: nil)
    @server_log = +''
    begin
      line = @wait.gets
      flunk "Server exited before booting:\n#{@server_log}" unless line
      STDOUT.syswrite "#{line}\n" if log
      @server_log << line
    end until line.include?('Use Ctrl-C to stop')
  end

  # Runs `pumactl start` in a thread. If startup fails, ControlCLI#run prints
  # the error and calls `exit 1`. A SystemExit in any thread ends the whole
  # test process without a report, so catch it here and close the pipe so
  # wait_booted fails with the server log instead.
  def start_control_server(opts)
    control_cli = Puma::ControlCLI.new (opts + ["start"]), @ready, @ready
    Thread.new do
      control_cli.run
    rescue SystemExit
      nil
    ensure
      @ready.close
    end
  end

  # Lets the control server bind port 0, then reads the port it got from the
  # log. Picking a free port ahead of time races with other parallel tests.
  def control_url_with_bound_port(url)
    port = @server_log[%r{Starting control server on \w+://(?:\[[^\]]+\]|[^:/?]+):(\d+)}, 1]
    assert port, "Control server port not found in log:\n#{@server_log}"
    url.sub(':0', ":#{port}")
  end

  def teardown
    @wait.close
    @ready.close unless @ready.closed?
  end

  def with_config_file(path_to_config, port)
    path = Pathname.new(path_to_config)
    Dir.mktmpdir do |tmp_dir|
      Dir.chdir(tmp_dir) do
        FileUtils.mkdir_p(path.dirname)
        File.open(path, "w") { |f| f << "port #{port}" }
        yield
      end
    end
  end

  def test_blank_command
    assert_system_exit_with_cli_output [], "Available commands: #{Puma::ControlCLI::CMD_PATH_SIG_MAP.keys.join(", ")}"
  end

  def test_invalid_command
    assert_system_exit_with_cli_output ['an-invalid-command'], 'Invalid command: an-invalid-command'
  end

  def test_config_file
    control_cli = Puma::ControlCLI.new ["--config-file", "test/config/state_file_testing_config.rb", "halt"]
    assert_equal "t3-pid", control_cli.instance_variable_get(:@pidfile)
  ensure
    File.unlink "t3-pid" if File.file? "t3-pid"
  end

  def test_app_env_without_environment
    env = { 'APP_ENV' => 'test' }
    control_cli = Puma::ControlCLI.new ['halt'], env: env
    assert_equal 'test', control_cli.instance_variable_get(:@environment)
  end

  def test_rack_env_without_environment
    env = { "RACK_ENV" => "test" }
    control_cli = Puma::ControlCLI.new ["halt"], env: env
    assert_equal "test", control_cli.instance_variable_get(:@environment)
  end

  def test_app_env_precedence
    env = { 'APP_ENV' => nil, 'RACK_ENV' => nil, 'RAILS_ENV' => 'production' }
    control_cli = Puma::ControlCLI.new ['halt'], env: env
    assert_equal 'production', control_cli.instance_variable_get(:@environment)

    env = { 'APP_ENV' => nil, 'RACK_ENV' => 'test', 'RAILS_ENV' => 'production' }
    control_cli = Puma::ControlCLI.new ['halt'], env: env
    assert_equal 'test', control_cli.instance_variable_get(:@environment)

    env = { 'APP_ENV' => 'development', 'RACK_ENV' => 'test', 'RAILS_ENV' => 'production' }
    control_cli = Puma::ControlCLI.new ['halt'], env: env
    assert_equal 'development', control_cli.instance_variable_get(:@environment)

    control_cli = Puma::ControlCLI.new ['-e', 'test', 'halt'], env: env
    assert_equal 'test', control_cli.instance_variable_get(:@environment)
  end

  def test_environment_without_app_env
    env = { 'APP_ENV' => nil, 'RACK_ENV' => nil, 'RAILS_ENV' => nil }

    control_cli = Puma::ControlCLI.new ['halt'], env: env
    assert_nil control_cli.instance_variable_get(:@environment)

    control_cli = Puma::ControlCLI.new ['-e', 'test', 'halt'], env: env
    assert_equal 'test', control_cli.instance_variable_get(:@environment)
  end

  def test_environment_without_rack_env
    env = { "RACK_ENV" => nil, 'RAILS_ENV' => nil }

    control_cli = Puma::ControlCLI.new ["halt"], env: env
    assert_nil control_cli.instance_variable_get(:@environment)

    control_cli = Puma::ControlCLI.new ["-e", "test", "halt"]
    assert_equal "test", control_cli.instance_variable_get(:@environment)
  end

  def test_environment_with_rack_env
    env = { "RACK_ENV" => "production" }

    control_cli = Puma::ControlCLI.new ["halt"], env: env
    assert_equal "production", control_cli.instance_variable_get(:@environment)

    control_cli = Puma::ControlCLI.new ["-e", "test", "halt"], env: env
    assert_equal "test", control_cli.instance_variable_get(:@environment)
  end

  def test_environment_specific_config_file_exist
    port = UniquePort.call
    puma_config_file = "config/puma.rb"
    production_config_file = "config/puma/production.rb"

    env = { "RACK_ENV" => nil }

    with_config_file(puma_config_file, port) do
      control_cli = Puma::ControlCLI.new ["-e", "production", "halt"], env: env
      assert_equal puma_config_file, control_cli.instance_variable_get(:@config_file)
    end

    with_config_file(production_config_file, port) do
      control_cli = Puma::ControlCLI.new ["-e", "production", "halt"], env: env
      assert_equal production_config_file, control_cli.instance_variable_get(:@config_file)
    end
  end

  def test_default_config_file_exist
    port = UniquePort.call
    puma_config_file = "config/puma.rb"
    development_config_file = "config/puma/development.rb"

    env = { "RACK_ENV" => nil, 'RAILS_ENV' => nil }

    with_config_file(puma_config_file, port) do
      control_cli = Puma::ControlCLI.new ["halt"], env: env
      assert_equal puma_config_file, control_cli.instance_variable_get(:@config_file)
    end

    with_config_file(development_config_file, port) do
      control_cli = Puma::ControlCLI.new ["halt"], env: env
      assert_equal development_config_file, control_cli.instance_variable_get(:@config_file)
    end
  end

  def test_config_file_environment_overrides_env_vars
    Dir.mktmpdir do |dir|
      cfg = File.join(dir, "puma.rb")
      File.write(cfg, %(environment "production"\n))

      %w[APP_ENV RACK_ENV RAILS_ENV].each do |var|
        env = { var => "development" }
        control_cli = Puma::ControlCLI.new(["-F", cfg, "start"], StringIO.new, StringIO.new, env: env)
        assert_equal "production", control_cli.instance_variable_get(:@config).options[:environment],
          "config file environment should override #{var}"
      end

      env = { "RAILS_ENV" => "development" }
      control_cli = Puma::ControlCLI.new(["-F", cfg, "-e", "staging", "start"], StringIO.new, StringIO.new, env: env)
      assert_equal "staging", control_cli.instance_variable_get(:@config).options[:environment]

      no_env_cfg = File.join(dir, "no_env_puma.rb")
      File.write(no_env_cfg, "port 0\n")
      control_cli = Puma::ControlCLI.new(["-F", no_env_cfg, "start"], StringIO.new, StringIO.new, env: { "RAILS_ENV" => "staging" })
      assert_equal "staging", control_cli.instance_variable_get(:@config).options[:environment]
    end
  end

  def test_start_run_args_only_includes_explicit_environment
    Dir.mktmpdir do |dir|
      cfg = File.join(dir, "puma.rb")
      File.write(cfg, %(environment "production"\n))

      env = { "RAILS_ENV" => "development" }
      captured_argv = nil
      fake_launcher = Object.new
      fake_launcher.define_singleton_method(:run) { nil }

      Puma::Launcher.stub(:new, ->(_config, argv:, **_kwargs) { captured_argv = argv; fake_launcher }) do
        Puma::ControlCLI.new(["-F", cfg, "start"], StringIO.new, StringIO.new, env: env).run
        refute_includes captured_argv, "-e"

        Puma::ControlCLI.new(["-F", cfg, "-e", "staging", "start"], StringIO.new, StringIO.new, env: env).run
        assert_includes captured_argv, "-e"
        assert_equal "staging", captured_argv[captured_argv.index("-e") + 1]
      end
    end
  end

  def test_control_no_token
    opts = [
      "--config-file", "test/config/control_no_token.rb",
      "start"
    ]

    control_cli = Puma::ControlCLI.new opts, @ready, @ready
    assert_equal 'none', control_cli.instance_variable_get(:@control_auth_token)
  end

  def test_control_url_and_status
    host = "localhost"
    port = UniquePort.call
    url = "tcp://#{host}:#{port}/"

    opts = [
      "--control-url", url,
      "--control-token", "ctrl",
      "--config-file", "test/config/app.rb"
    ]

    t = start_control_server opts

    wait_booted # read server log

    bind_port = @server_log[/Listening on http:.+:(\d+)$/, 1].to_i
    s = TCPSocket.new host, bind_port
    s << "GET / HTTP/1.0\r\n\r\n"
    body = s.read
    assert_includes body, "200 OK"
    assert_includes body, "embedded app"

    assert_command_cli_output opts + ["status"], "Puma is started"
    assert_command_cli_output opts + ["stop"], "Command stop sent success"

    assert_kind_of Thread, t.join, "server didn't stop"
  end

  def test_data_only_control_command_routing
    skip_if :windows
    require 'puma/cli'

    Dir.mktmpdir do |dir|
      config = File.join(dir, 'puma.rb')
      state = File.join(dir, 'puma.state')
      pidfile = File.join(dir, 'puma.pid')
      File.write(pidfile, Process.pid.to_s)
      File.write(config, <<~CONFIG)
        pidfile #{pidfile.inspect}
        activate_control_app 'tcp://127.0.0.1:9394', no_token: true, data_only: true
      CONFIG
      Puma::CLI.new(['-C', config, '-S', state]).launcher.write_state

      control = Class.new(Puma::ControlCLI) do
        def send_signal
          [:signal, @pid]
        end

        def send_request
          [:request, @control_url]
        end
      end

      signal_commands = %w[phased-restart restart stop halt refork]
      request_commands = %w[stats gc-stats status gc]
      [['-S', state], ['-F', config]].each do |opts|
        signal_commands.each do |command|
          assert_equal [:signal, Process.pid], control.new(opts + [command]).run, "#{opts.first} #{command}"
        end
        request_commands.each do |command|
          assert_equal [:request, 'tcp://127.0.0.1:9394'], control.new(opts + [command]).run, "#{opts.first} #{command}"
        end
      end
    end
  end

  # This checks that a 'signal only' command is sent
  # they are defined by the `Puma::ControlCLI::NO_REQ_COMMANDS` array
  # test is skipped unless NO_REQ_COMMANDS is defined
  def test_control_url_with_signal_only_cmd
    skip_if :windows
    skip unless defined? Puma::ControlCLI::NO_REQ_COMMANDS
    host = "127.0.0.1"
    port = UniquePort.call
    url = "tcp://#{host}:#{port}/"

    opts = [
      "--control-url", url,
      "--control-token", "ctrl",
      "--config-file", "test/config/app.rb",
      "--pid", "1234"
    ]
    cmd = Puma::ControlCLI::NO_REQ_COMMANDS.first
    log = +''
    control_cli = Puma::ControlCLI.new (opts + [cmd]), @ready, @ready

    def control_cli.send_signal
      message "send_signal #{@command}\n"
    end
    def control_cli.send_request
      message "send_request #{@command}\n"
    end

    control_cli.run
    @ready.close

    log = @wait.read

    assert_includes log, "send_signal #{cmd}"
    refute_includes log, 'send_request'
  end

  def control_ssl_certificate(ip)
    require 'openssl'
    key = OpenSSL::PKey::RSA.generate(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=localhost')
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    factory = OpenSSL::X509::ExtensionFactory.new
    factory.subject_certificate = factory.issuer_certificate = cert
    cert.add_extension factory.create_extension('subjectAltName', "IP:#{ip}")
    cert.add_extension factory.create_extension('basicConstraints', 'CA:FALSE', true)
    cert.sign(key, OpenSSL::Digest::SHA256.new)
    [key, cert]
  end

  def control_ssl(host)
    skip_unless :ssl
    ip = host&.start_with?('[') ? host[1..-2] : host

    Dir.mktmpdir do |dir|
      key, cert = control_ssl_certificate(ip)
      cert_path = File.join(dir, 'cert.pem')
      File.write(cert_path, cert.to_pem)
      query = if Puma.jruby?
        keystore = File.join(dir, 'control.p12')
        File.binwrite(keystore, OpenSSL::PKCS12.create('password', 'puma', key, cert).to_der)
        "keystore=#{keystore}&keystore-pass=password&keystore-type=pkcs12"
      else
        key_path = File.join(dir, 'key.pem')
        File.write(key_path, key.to_pem)
        "key=#{key_path}&cert=#{cert_path}"
      end

      url = "ssl://#{host}:0?#{query}"
      opts = [
        "--control-url", url,
        "--control-token", "ctrl",
        "--control-ca-file", cert_path,
        "--config-file", "test/config/app.rb"
      ]

      t = start_control_server opts

      wait_booted
      opts[1] = control_url_with_bound_port url

      assert_command_cli_output opts + ["status"], "Puma is started"
      assert_command_cli_output opts + ["stop"], "Command stop sent success"

      assert_kind_of Thread, t.join, "server didn't stop"
    end
  end


  def test_control_ssl_ipv4
    skip_unless :ssl
    control_ssl '127.0.0.1'
  end

  def test_control_ssl_ipv6
    skip_unless :ssl
    control_ssl '[::1]'
  end

  def assert_control_ssl_rejected(cert_ip, trusted:)
    key, cert = control_ssl_certificate(cert_ip)
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.cert = cert
    ctx.key = key
    server = TCPServer.new('127.0.0.1', 0)
    thread = Thread.new do
      socket = OpenSSL::SSL::SSLSocket.new(server.accept, ctx)
      socket.sync_close = true
      socket.accept
      socket.gets
    rescue OpenSSL::SSL::SSLError, EOFError, Errno::ECONNRESET
      nil
    ensure
      socket&.sysclose
    end

    Dir.mktmpdir do |dir|
      cert_path = File.join(dir, 'cert.pem')
      File.write(cert_path, cert.to_pem)
      opts = ['--control-url', "ssl://127.0.0.1:#{server.addr[1]}", '--control-token', 'secret']
      opts.concat(['--control-ca-file', cert_path]) if trusted

      assert_raises(OpenSSL::SSL::SSLError) do
        Puma::ControlCLI.new(opts + ['stats'], @ready, @ready).send_request
      end
      assert_kind_of Thread, thread.join(5), 'control server did not finish'
      assert_nil thread.value
    end
  ensure
    thread&.kill&.join
    server&.close
  end

  def test_control_ssl_rejects_untrusted_certificate
    skip_unless :ssl
    assert_control_ssl_rejected('127.0.0.1', trusted: false)
  end

  def test_control_ssl_rejects_wrong_host
    skip_unless :ssl
    assert_control_ssl_rejected('127.0.0.2', trusted: true)
  end

  def test_control_aunix
    skip_unless :aunix

    url = "unix://@test_control_aunix.unix"

    opts = [
      "--control-url", url,
      "--control-token", "ctrl",
      "--config-file", "test/config/app.rb"
    ]

    t = start_control_server opts

    wait_booted

    assert_command_cli_output opts + ["status"], "Puma is started"
    assert_command_cli_output opts + ["stop"], "Command stop sent success"

    assert_kind_of Thread, t.join, "server didn't stop"
  end

  def test_control_ipv6
    url = "tcp://[::1]:0"

    opts = [
      "--control-url", url,
      "--control-token", "ctrl",
      "--config-file", "test/config/app.rb"
    ]

    t = start_control_server opts

    wait_booted
    opts[1] = control_url_with_bound_port url

    assert_command_cli_output opts + ["status"], "Puma is started"
    assert_command_cli_output opts + ["stop"], "Command stop sent success"

    assert_kind_of Thread, t.join, "server didn't stop"
  end

  def test_start_evaluates_config_once
    Dir.mktmpdir do |dir|
      marker = File.join(dir, "evals.txt")
      cfg = File.join(dir, "puma.rb")
      File.write(cfg, <<~RUBY)
        port 0
        app { [200, {}, ["OK"]] }
        File.open(#{marker.inspect}, "a") { |f| f.puts(Puma.cli_config ? "with_cli_config" : "without_cli_config") }
      RUBY

      url = "tcp://127.0.0.1:0"
      opts = [
        "--control-url", url,
        "--control-token", "ctrl",
        "--config-file", cfg
      ]

      t = start_control_server opts
      wait_booted
      bound_url = control_url_with_bound_port url

      assert_command_cli_output ["--control-url", bound_url, "--control-token", "ctrl", "stop"], "Command stop sent success"
      assert_kind_of Thread, t.join, "server didn't stop"

      assert_equal ["with_cli_config\n"], File.readlines(marker)
    end
  end

  def test_restart_fallback_to_start_evaluates_config_once
    skip_if :windows
    skip_if :jruby

    Dir.mktmpdir do |dir|
      dead_pid = Process.spawn(RbConfig.ruby, "-e", "")
      Process.wait(dead_pid)

      pidfile = File.join(dir, "puma.pid")
      File.write(pidfile, dead_pid.to_s)

      marker = File.join(dir, "evals.txt")
      cfg = File.join(dir, "puma.rb")
      File.write(cfg, <<~RUBY)
        port 0
        pidfile #{pidfile.inspect}
        app { [200, {}, ["OK"]] }
        File.open(#{marker.inspect}, "a") { |f| f.puts("starting") }
        at_exit { File.open(#{marker.inspect}, "a") { |f| f.puts("exiting") } }
      RUBY

      out_r, out_w = IO.pipe
      pid = Process.spawn(
        RbConfig.ruby, "-Ilib", "bin/pumactl", "-F", cfg, "restart",
        out: out_w, err: out_w
      )
      out_w.close

      booted = false
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
      output = +""
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        if out_r.wait_readable(0.1)
          line = out_r.gets
          break unless line
          output << line
          if line.include?("Use Ctrl-C to stop")
            booted = true
            break
          end
        end
      end

      assert booted, "pumactl restart fallback did not boot:\n#{output}"

      Process.kill("INT", pid)
      Process.wait(pid)
      out_r.close

      assert_equal ["starting\n", "exiting\n"], File.readlines(marker)
    ensure
      if pid
        begin
          Process.kill("KILL", pid)
          Process.wait(pid)
        rescue Errno::ESRCH, Errno::ECHILD
        end
      end
      out_r.close if out_r && !out_r.closed?
      out_w.close if out_w && !out_w.closed?
    end
  end

  def test_control_url_preserves_config_token_on_start_and_stats
    Dir.mktmpdir do |dir|
      cfg = File.join(dir, "puma.rb")
      File.write(cfg, <<~RUBY)
        port 0
        activate_control_app "tcp://127.0.0.1:0", { auth_token: "from_config" }
        app { [200, {}, ["OK"]] }
      RUBY

      url = "tcp://127.0.0.1:0"
      t = start_control_server ["-F", cfg, "-C", url]
      wait_booted
      bound_url = control_url_with_bound_port url

      assert_command_cli_output ["-F", cfg, "-C", bound_url, "stats"], "Command stats sent success"
      assert_command_cli_output ["-C", bound_url, "-T", "from_config", "stop"], "Command stop sent success"
      assert_kind_of Thread, t.join, "server didn't stop"
    end
  end

  def test_control_url_uses_token_from_mode_hook_unless_overridden
    Dir.mktmpdir do |dir|
      cfg = File.join(dir, "puma.rb")
      File.write(cfg, <<~RUBY)
        workers 0
        single do
          activate_control_app "tcp://127.0.0.1:0", auth_token: "from_hook"
        end
      RUBY

      opts = ["-F", cfg, "--control-token-header"]
      assert_includes capture_control_request(opts), "Authorization: Bearer from_hook"
      assert_includes capture_control_request(opts + ["-T", "from_cli"]), "Authorization: Bearer from_cli"
    end
  end

  def test_control_url_generates_token_when_none_configured
    opts = ["-F", "test/config/app.rb", "-C", "tcp://127.0.0.1:0", "start"]
    tokens = Array.new(2) do
      Puma::ControlCLI.new(opts.dup).instance_variable_get(:@config).options[:control_auth_token]
    end
    tokens.each { |token| refute_empty token }
    refute_equal tokens.first, tokens.last
  end

  def test_start_control_token_flag_overrides_config
    Dir.mktmpdir do |dir|
      cfg = File.join(dir, "puma.rb")
      File.write(cfg, <<~RUBY)
        port 0
        activate_control_app "tcp://127.0.0.1:0", { auth_token: "from_config" }
        app { [200, {}, ["OK"]] }
      RUBY

      opts = ["--control-token", "from_cli", "--config-file", cfg]
      t = start_control_server opts
      wait_booted

      url = control_url_with_bound_port("tcp://127.0.0.1:0")
      assert_command_cli_output ["--control-url", url, "--control-token", "from_cli", "status"], "Puma is started"
      assert_command_cli_output ["--control-url", url, "--control-token", "from_cli", "stop"], "Command stop sent success"
      assert_kind_of Thread, t.join, "server didn't stop"
    end
  end

  def test_control_token_header_flag
    cli = Puma::ControlCLI.new(["halt"])
    assert_equal false, cli.instance_variable_get(:@control_token_header)

    cli = Puma::ControlCLI.new(["--control-token-header", "halt"])
    assert_equal true, cli.instance_variable_get(:@control_token_header)

    cli = Puma::ControlCLI.new(["--control-token-header", "--no-control-token-header", "halt"])
    assert_equal false, cli.instance_variable_get(:@control_token_header)
  end

  def test_control_token_header_is_default_in_v9
    default = Puma::ControlCLI.new(["halt"]).instance_variable_get(:@control_token_header)
    if default
      assert default
    else
      refute_operator Gem::Version.new(Puma::Const::PUMA_VERSION), :>=, Gem::Version.new("9"),
        "Default --control-token-header to true in Puma::ControlCLI"
    end
  end

  def capture_control_request(opts)
    server = TCPServer.new('127.0.0.1', 0)
    received = nil
    thread = Thread.new do
      socket = server.accept
      received = +""
      while (line = socket.gets)
        received << line
        break if line == "\r\n"
      end
      socket.write "HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n{}"
      socket.close
    end

    url = "tcp://127.0.0.1:#{server.addr[1]}"
    out = StringIO.new
    Puma::ControlCLI.new(["--control-url", url, *opts, "stats"], out, out).send_request
    assert_kind_of Thread, thread.join(5)
    received
  ensure
    thread&.kill&.join
    server&.close
  end

  def test_control_token_header_request_format
    req = capture_control_request(["--control-token", "secret", "--control-token-header"])
    assert_includes req, "GET /stats HTTP/1.0\r\n"
    assert_includes req, "Authorization: Bearer secret\r\n"
    refute_includes req, "token="

    req = capture_control_request(["--control-token", "secret", "--no-control-token-header"])
    assert_includes req, "GET /stats?token=secret HTTP/1.0\r\n"
    refute_includes req, "Authorization:"

    ["", "none"].each do |token|
      req = capture_control_request(["--control-token", token, "--control-token-header"])
      assert_includes req, "GET /stats HTTP/1.0\r\n"
      refute_includes req, "Authorization:"
      refute_includes req, "token="
    end

    req = capture_control_request(["--control-token-header"])
    assert_includes req, "GET /stats HTTP/1.0\r\n"
    refute_includes req, "Authorization:"
    refute_includes req, "token="
  end

  def test_control_token_header_rejects_crlf
    server = TCPServer.new('127.0.0.1', 0)
    url = "tcp://127.0.0.1:#{server.addr[1]}"

    bad_tokens = ["bad\r\ntoken", "bad\ntoken", "bad\rtoken"]
    ["--control-token-header", "--no-control-token-header"].each do |flag|
      bad_tokens.each do |token|
        out = StringIO.new
        cli = Puma::ControlCLI.new(["--control-url", url, "--control-token", token, flag, "stats"], out, out)
        err = assert_raises(RuntimeError) { cli.send_request }
        assert_includes err.message, "Invalid control auth token"
        refute server.wait_readable(0.01), "should not connect before validating token"
      end
    end
  ensure
    server&.close
  end

  def test_control_token_header_numeric_token_from_state_file
    require 'puma/state_file'

    server = TCPServer.new('127.0.0.1', 0)
    received = nil
    thread = Thread.new do
      socket = server.accept
      received = +""
      while (line = socket.gets)
        received << line
        break if line == "\r\n"
      end
      socket.write "HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n{}"
      socket.close
    end

    Dir.mktmpdir do |dir|
      state_path = File.join(dir, "puma.state")
      sf = Puma::StateFile.new
      sf.control_url = "tcp://127.0.0.1:#{server.addr[1]}"
      sf.control_auth_token = "12345"
      sf.save(state_path)

      out = StringIO.new
      cli = Puma::ControlCLI.new(["-S", state_path, "--control-token-header", "stats"], out, out)
      cli.prepare_configuration
      cli.send_request
      assert_kind_of Thread, thread.join(5)
      assert_includes received, "Authorization: Bearer 12345\r\n"
    end
  ensure
    thread&.kill&.join
    server&.close
  end

  def test_control_token_header_end_to_end
    url = "tcp://127.0.0.1:0"
    opts = [
      "--control-url", url,
      "--control-token", "ctrl",
      "--config-file", "test/config/app.rb"
    ]

    t = start_control_server opts
    wait_booted
    bound_url = control_url_with_bound_port url

    client_opts = ["--control-url", bound_url, "--control-token", "ctrl", "--control-token-header"]
    assert_command_cli_output client_opts + ["stats"], "Command stats sent success"
    assert_command_cli_output client_opts + ["stop"], "Command stop sent success"

    assert_kind_of Thread, t.join, "server didn't stop"
  end

  private

  def assert_command_cli_output(options, expected_out)
    @rd, @wr = IO.pipe
    cmd = Puma::ControlCLI.new(options, @wr, @wr)
    begin
      cmd.run
    rescue SystemExit
    end
    @wr.close
    if String === expected_out
      assert_includes @rd.read, expected_out
    else
      assert_match expected_out, @rd.read
    end
  ensure
    @rd.close
  end

  def assert_system_exit_with_cli_output(options, expected_out)
    @rd, @wr = IO.pipe

    response = assert_raises(SystemExit) do
      Puma::ControlCLI.new(options, @wr, @wr).run
    end
    @wr.close

    assert_equal(response.status, 1)
    if String === expected_out
      assert_includes @rd.read, expected_out
    else
      assert_match expected_out, @rd.read
    end
  ensure
    @rd.close
  end
end
