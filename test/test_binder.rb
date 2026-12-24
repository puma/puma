# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/ssl" if ::Puma::HAS_SSL
require_relative "helpers/tmp_path"

require "tmpdir"

require "puma/binder"
require "puma/events"
require "puma/configuration"
require "puma/server"

class TestBinderBase < PumaTest
  include SSLHelper if ::Puma::HAS_SSL
  include TmpPath

  def setup
    @log_writer = Puma::LogWriter.strings
    @config = Puma::Configuration.new
    @config.clamp
    @binder = Puma::Binder.new(@log_writer, @config.options)
  end

  def teardown
    @binder.ios.reject! { |io| Minitest::Mock === io || io.to_io.closed? }
    @binder.close
    @binder.unix_paths.select! { |path| File.exist? path }
    @binder.close_listeners
  end

  private

  def ssl_context_for_binder(binder = @binder)
    binder.ios[0].instance_variable_get(:@ctx)
  end

  def activate_sockets_on(binder, *socks)
    fds = socks.map do |sock|
      sock.autoclose = false
      sock.fileno
    end
    binder.define_singleton_method(:socket_activation_fd) { |int| fds.fetch(int) }
    binder.create_activated_fds({ "LISTEN_FDS" => socks.length.to_s, "LISTEN_PID" => $$.to_s })
  end

  def close_socket_if_open(sock)
    sock.close if sock && !sock.closed?
  rescue Errno::EBADF
  end
end

class TestBinderParallel < TestBinderBase
  parallelize_me!

  def test_synthesize_binds_from_activated_fds_no_sockets
    binds = ['tcp://0.0.0.0:3000']
    result = @binder.synthesize_binds_from_activated_fs(binds, true)

    assert_equal ['tcp://0.0.0.0:3000'], result
  end

  def test_synthesize_binds_from_activated_fds_non_matching_together
    binds = ['tcp://0.0.0.0:3000']
    sockets = {['tcp', '0.0.0.0', '5000'] => nil}
    @binder.instance_variable_set(:@activated_sockets, sockets)
    result = @binder.synthesize_binds_from_activated_fs(binds, false)

    assert_equal ['tcp://0.0.0.0:3000', 'tcp://0.0.0.0:5000'], result
  end

  def test_synthesize_binds_from_activated_fds_non_matching_only
    binds = ['tcp://0.0.0.0:3000']
    sockets = {['tcp', '0.0.0.0', '5000'] => nil}
    @binder.instance_variable_set(:@activated_sockets, sockets)
    result = @binder.synthesize_binds_from_activated_fs(binds, true)

    assert_equal ['tcp://0.0.0.0:5000'], result
  end

  def test_synthesize_binds_from_activated_fds_complex_binds
    binds = [
      'tcp://0.0.0.0:3000',
      'ssl://192.0.2.100:5000',
      'ssl://192.0.2.101:5000?no_tlsv1=true',
      'unix:///run/puma.sock'
    ]
    sockets = {
      ['tcp', '0.0.0.0', '5000'] => nil,
      ['tcp', '192.0.2.100', '5000'] => nil,
      ['tcp', '192.0.2.101', '5000'] => nil,
      ['unix', '/run/puma.sock'] => nil
    }
    @binder.instance_variable_set(:@activated_sockets, sockets)
    result = @binder.synthesize_binds_from_activated_fs(binds, false)

    expected = ['tcp://0.0.0.0:3000', 'ssl://192.0.2.100:5000', 'ssl://192.0.2.101:5000?no_tlsv1=true', 'unix:///run/puma.sock', 'tcp://0.0.0.0:5000']
    assert_equal expected, result
  end

  def test_runs_before_parse_hooks
    mock = Minitest::Mock.new
    proc = -> { mock.call }

    @binder.before_parse(&proc)

    mock.expect(:call, nil)

    @binder.parse ["tcp://localhost:0"]

    assert_mock mock
    assert_equal @binder.instance_variable_get(:@before_parse), [proc]
  end

  def test_localhost_addresses_dont_alter_listeners_for_tcp_addresses
    @binder.parse ["tcp://localhost:0"], @log_writer

    assert_empty @binder.listeners
  end

  def test_home_alters_listeners_for_tcp_addresses
    port = UniquePort.call
    @binder.parse ["tcp://127.0.0.1:#{port}"], @log_writer

    assert_equal "tcp://127.0.0.1:#{port}", @binder.listeners[0][0]
    assert_kind_of TCPServer, @binder.listeners[0][1]
  end

  def test_connected_ports
    ports = (1..3).map { |_| UniquePort.call }

    @binder.parse(ports.map { |p| "tcp://localhost:#{p}" }, @log_writer)

    assert_equal ports, @binder.connected_ports
  end

  def test_localhost_addresses_dont_alter_listeners_for_ssl_addresses
    skip_unless :ssl
    @binder.parse ["ssl://localhost:0?#{ssl_query}"], @log_writer

    assert_empty @binder.listeners
  end

  def test_home_alters_listeners_for_ssl_addresses
    skip_unless :ssl
    port = UniquePort.call
    @binder.parse ["ssl://127.0.0.1:#{port}?#{ssl_query}"], @log_writer

    assert_equal "ssl://127.0.0.1:#{port}?#{ssl_query}", @binder.listeners[0][0]
    assert_kind_of TCPServer, @binder.listeners[0][1]
  end

  def test_correct_zero_port
    @binder.parse ["tcp://localhost:0"], @log_writer

    m = %r!http://127.0.0.1:(\d+)!.match(@log_writer.stdout.string)
    port = m[1].to_i

    refute_equal 0, port
  end

  def test_correct_zero_port_ssl
    skip_unless :ssl

    ssl_regex = %r!ssl://127.0.0.1:(\d+)!

    @binder.parse ["ssl://localhost:0?#{ssl_query}"], @log_writer

    port = ssl_regex.match(@log_writer.stdout.string)[1].to_i

    refute_equal 0, port
  end

  def test_logs_all_localhost_bindings
    @binder.parse ["tcp://localhost:0"], @log_writer

    assert_match %r!http://127.0.0.1:(\d+)!, @log_writer.stdout.string
    if Socket.ip_address_list.any? {|i| i.ipv6_loopback? }
      assert_match %r!http://\[::1\]:(\d+)!, @log_writer.stdout.string
    end
  end

  def test_logs_all_localhost_bindings_ssl
    skip_unless :ssl

    @binder.parse ["ssl://localhost:0?#{ssl_query}"], @log_writer

    assert_match %r!ssl://127.0.0.1:(\d+)!, @log_writer.stdout.string
    if Socket.ip_address_list.any? {|i| i.ipv6_loopback? }
      assert_match %r!ssl://\[::1\]:(\d+)!, @log_writer.stdout.string
    end
  end

  def test_allows_both_ssl_and_tcp
    assert_parsing_logs_uri [:ssl, :tcp]
  end

  def test_allows_both_unix_and_tcp
    skip_if :jruby # Undiagnosed thread race. TODO fix
    assert_parsing_logs_uri [:unix, :tcp]
  end

  def test_allows_both_tcp_and_unix
    assert_parsing_logs_uri [:tcp, :unix]
  end

  def test_unix_unsupported
    skip_if :unix

    error = assert_raises(RuntimeError) { @binder.parse ['unix://puma.sock'], @log_writer }
    assert_equal "UNIX sockets are not supported on #{RUBY_PLATFORM}", error.message
  end

  def test_pre_existing_unix
    skip_unless :unix

    unix_path = tmp_path('.sock')
    File.open(unix_path, mode: 'wb') { |f| f.puts 'pre existing' }
    @binder.parse ["unix://#{unix_path}"], @log_writer

    assert_match %r!unix://#{unix_path}!, @log_writer.stdout.string

    refute_includes @binder.unix_paths, unix_path

    @binder.close_listeners

    assert File.exist?(unix_path)

  ensure
    if UNIX_SKT_EXIST
      File.unlink unix_path if File.exist? unix_path
    end
  end

  def test_binder_tcp_defaults_to_low_latency_off
    skip_if :jruby
    @binder.parse ["tcp://0.0.0.0:0"], @log_writer

    socket = @binder.listeners.first.last

    refute socket.getsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY).bool
  end

  def test_binder_tcp_parses_nil_low_latency
    skip_if :jruby
    @binder.parse ["tcp://0.0.0.0:0?low_latency"], @log_writer

    socket = @binder.listeners.first.last

    assert socket.getsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY).bool
  end

  def test_binder_tcp_parses_true_low_latency
    skip_if :jruby
    @binder.parse ["tcp://0.0.0.0:0?low_latency=true"], @log_writer

    socket = @binder.listeners.first.last

    assert socket.getsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY).bool
  end

  def test_binder_parses_false_low_latency
    skip_if :jruby
    @binder.parse ["tcp://0.0.0.0:0?low_latency=false"], @log_writer

    socket = @binder.listeners.first.last

    refute socket.getsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY).bool
  end

  def test_binder_ssl_defaults_to_true_low_latency
    skip_unless :ssl
    skip_if :jruby
    @binder.parse ["ssl://0.0.0.0:0?#{ssl_query}"], @log_writer

    socket = @binder.listeners.first.last

    assert socket.to_io.getsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY).bool
  end

  def test_binder_ssl_parses_false_low_latency
    skip_unless :ssl
    skip_if :jruby
    @binder.parse ["ssl://0.0.0.0:0?#{ssl_query}&low_latency=false"], @log_writer

    socket = @binder.listeners.first.last

    refute socket.to_io.getsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY).bool
  end

  def test_binder_parses_tlsv1_disabled
    skip_unless :ssl
    @binder.parse ["ssl://0.0.0.0:0?#{ssl_query}&no_tlsv1=true"], @log_writer

    assert ssl_context_for_binder.no_tlsv1
  end

  def test_binder_parses_tlsv1_enabled
    skip_unless :ssl
    @binder.parse ["ssl://0.0.0.0:0?#{ssl_query}&no_tlsv1=false"], @log_writer

    refute ssl_context_for_binder.no_tlsv1
  end

  def test_binder_parses_tlsv1_tlsv1_1_unspecified_defaults_to_enabled
    skip_unless :ssl
    @binder.parse ["ssl://0.0.0.0:0?#{ssl_query}"], @log_writer

    refute ssl_context_for_binder.no_tlsv1
    refute ssl_context_for_binder.no_tlsv1_1
  end

  def test_binder_parses_tlsv1_1_disabled
    skip_unless :ssl
    @binder.parse ["ssl://0.0.0.0:0?#{ssl_query}&no_tlsv1_1=true"], @log_writer

    assert ssl_context_for_binder.no_tlsv1_1
  end

  def test_binder_parses_tlsv1_1_enabled
    skip_unless :ssl
    @binder.parse ["ssl://0.0.0.0:0?#{ssl_query}&no_tlsv1_1=false"], @log_writer

    refute ssl_context_for_binder.no_tlsv1_1
  end

  def test_env_contains_protoenv
    skip_unless :ssl
    @binder.parse ["ssl://localhost:0?#{ssl_query}"], @log_writer

    env_hash = @binder.envs[@binder.ios.first]

    @binder.proto_env.each do |k,v|
      assert env_hash[k] == v
    end
  end

  def test_env_contains_stderr
    skip_unless :ssl
    @binder.parse ["ssl://localhost:0?#{ssl_query}"], @log_writer

    env_hash = @binder.envs[@binder.ios.first]

    assert_equal @log_writer.stderr, env_hash["rack.errors"]
  end

  def test_close_calls_close_on_ios
    @mocked_ios = [Minitest::Mock.new, Minitest::Mock.new]
    @mocked_ios.each { |m| m.expect(:close, true) }
    @binder.ios = @mocked_ios

    @binder.close

    assert @mocked_ios.map(&:verify).all?
  end

  def test_redirects_for_restart_creates_a_hash
    @binder.parse ["tcp://127.0.0.1:0"], @log_writer

    result = @binder.redirects_for_restart
    ios = @binder.listeners.map { |_l, io| io.to_i }

    ios.each { |int| assert_equal int, result[int] }
    assert result[:close_others]
  end

  def test_redirects_for_restart_env
    @binder.parse ["tcp://127.0.0.1:0"], @log_writer

    result = @binder.redirects_for_restart_env

    @binder.listeners.each_with_index do |l, i|
      assert_equal "#{l[1].to_i}:#{l[0]}", result["PUMA_INHERIT_#{i}"]
    end
  end

  def test_close_listeners_closes_ios
    @binder.parse ["tcp://127.0.0.1:#{UniquePort.call}"], @log_writer

    refute @binder.listeners.any? { |_l, io| io.closed? }

    @binder.close_listeners

    assert @binder.listeners.all? { |_l, io| io.closed? }
  end

  def test_close_listeners_closes_ios_unless_closed?
    @binder.parse ["tcp://127.0.0.1:0"], @log_writer

    bomb = @binder.listeners.first[1]
    bomb.close
    def bomb.close; raise "Boom!"; end # the bomb has been planted

    assert @binder.listeners.any? { |_l, io| io.closed? }

    @binder.close_listeners

    assert @binder.listeners.all? { |_l, io| io.closed? }
  end

  def test_listeners_file_unlink_if_unix_listener
    skip_unless :unix

    unix_path = tmp_path('.sock')
    @binder.parse ["unix://#{unix_path}"], @log_writer
    assert File.socket?(unix_path)

    @binder.close_listeners
    refute File.socket?(unix_path)
  end

  def test_close_listeners_is_idempotent_for_unix_sockets
    skip_unless :unix

    unix_path = tmp_path('.sock')
    @binder.parse ["unix://#{unix_path}"], @log_writer
    assert File.socket?(unix_path)

    @binder.close_listeners
    refute File.exist?(unix_path)
    refute_includes @binder.unix_paths, unix_path

    UNIXServer.open(unix_path) do |replacement|
      @binder.close_listeners

      assert File.socket?(unix_path)
      refute replacement.closed?
      UNIXSocket.open(unix_path, &:close)
    end
  ensure
    File.unlink unix_path if UNIX_SKT_EXIST && unix_path && File.exist?(unix_path)
  end

  def test_import_from_env_listen_inherit
    @binder.parse ["tcp://127.0.0.1:0"], @log_writer
    removals = @binder.create_inherited_fds(@binder.redirects_for_restart_env)

    @binder.listeners.each do |l, io|
      assert_equal io.to_i, @binder.inherited_fds[l]
    end
    assert_includes removals, "PUMA_INHERIT_0"
  end

  # Socket activation tests. We have to skip all of these on non-UNIX platforms
  # because the check that we do in the code only works if you support UNIX sockets.
  # This is OK, because systemd obviously only works on Linux.
  def test_socket_activation_tcp
    skip_unless :unix
    url = "127.0.0.1"
    port = UniquePort.call
    sock = Addrinfo.tcp(url, port).listen
    assert_activates_sockets(url: url, port: port, sock: sock)
  end

  def test_socket_activation_tcp_ipv6
    skip_unless :unix
    url = "::"
    port = UniquePort.call
    sock = Addrinfo.tcp(url, port).listen
    assert_activates_sockets(url: url, port: port, sock: sock)
  end

  def test_socket_activation_unix
    skip_if :jruby # Failing with what I think is a JRuby bug
    skip_unless :unix

    state_path = tmp_path('.state')
    sock = Addrinfo.unix(state_path).listen
    assert_activates_sockets(path: state_path, sock: sock)
  ensure
    File.unlink(state_path) rescue nil # JRuby race?
  end

  def test_rack_multithread_default_configuration
    assert @binder.proto_env["rack.multithread"]
  end

  def test_rack_multithread_custom_configuration
    conf = Puma::Configuration.new(max_threads: 1)
    conf.clamp

    binder = Puma::Binder.new(@log_writer, conf.options)

    refute binder.proto_env["rack.multithread"]
  end

  def test_take_activated_socket
    sock = Object.new
    @binder.activated_sockets[[:tcp, '127.0.0.1', 9293]] = sock

    assert_nil @binder.take_activated_socket('tcp://127.0.0.1:9294')
    assert_nil @binder.take_activated_socket('unix:///tmp/puma-ctl.sock')
    assert_equal [[:tcp, '127.0.0.1', 9293], sock], @binder.take_activated_socket('tcp://127.0.0.1:9293')
    assert_empty @binder.activated_sockets
  end

  def test_take_activated_socket_unix_path_with_space
    sock = Object.new
    @binder.activated_sockets[[:unix, '/tmp/puma control.sock']] = sock

    assert_equal [[:unix, '/tmp/puma control.sock'], sock],
                 @binder.take_activated_socket('unix:///tmp/puma%20control.sock')
    assert_empty @binder.activated_sockets
  end

  def test_rack_multiprocess_default_configuration
    refute @binder.proto_env["rack.multiprocess"]
  end

  def test_rack_multiprocess_custom_configuration
    conf = Puma::Configuration.new(workers: 1)
    conf.clamp

    binder = Puma::Binder.new(@log_writer, conf.options)

    assert binder.proto_env["rack.multiprocess"]
  end

  def test_parse_closes_unused_activated_tcp_socket
    skip_unless :unix

    port = UniquePort.call
    sock = Addrinfo.tcp("127.0.0.1", port).listen
    activate_sockets_on(@binder, sock)
    activated = @binder.activated_sockets.values.first

    @binder.parse ["tcp://127.0.0.1:0"], @log_writer

    assert_includes @log_writer.stdout.string, "* Closing unused activated socket: tcp://127.0.0.1:#{port}"
    assert activated.closed?
  ensure
    activated&.close unless activated&.closed?
  end

  def test_parse_closes_and_unlinks_unused_activated_unix_socket
    skip_unless :unix
    skip_if :jruby

    unix_path = tmp_path(".sock")
    sock = Addrinfo.unix(unix_path).listen
    activate_sockets_on(@binder, sock)
    activated = @binder.activated_sockets.values.first

    @binder.parse ["tcp://127.0.0.1:0"], @log_writer

    assert_includes @log_writer.stdout.string, "* Closing unused activated socket: unix://#{unix_path}"
    assert activated.closed?
    refute File.exist?(unix_path)
  ensure
    activated&.close unless activated&.closed?
  end

  def test_parse_inherits_tcp_fd
    skip_if :windows

    sock = TCPServer.new("127.0.0.1", 0)
    port = sock.addr[1]
    fd = sock.fileno
    sock.autoclose = false

    @binder.create_inherited_fds("PUMA_INHERIT_0" => "#{fd}:tcp://127.0.0.1:#{port}")
    @binder.parse ["tcp://127.0.0.1:#{port}"], @log_writer

    assert_includes @log_writer.stdout.string, "* Inherited tcp://127.0.0.1:#{port}"
    assert_equal [port], @binder.connected_ports

    client = TCPSocket.new("127.0.0.1", port)
    server_peer = @binder.ios.first.accept
    refute_nil server_peer
  ensure
    client&.close
    server_peer&.close
  end

  def test_parse_inherits_ssl_fd_and_redacts_log
    skip_unless :ssl
    skip_if :windows

    sock = TCPServer.new("127.0.0.1", 0)
    port = sock.addr[1]
    fd = sock.fileno
    sock.autoclose = false
    url = "ssl://127.0.0.1:#{port}?#{ssl_query}"

    @binder.create_inherited_fds("PUMA_INHERIT_0" => "#{fd}:#{url}")
    @binder.parse [url], @log_writer

    stdout = @log_writer.stdout.string
    assert_includes stdout, "* Inherited ssl://127.0.0.1:#{port}"
    refute_includes stdout, ssl_query
    assert_kind_of Puma::MiniSSL::Server, @binder.ios.first
    assert_equal [port], @binder.connected_ports
  end

  def test_parse_inherits_unix_fd
    skip_unless :unix
    skip_if :jruby

    unix_path = tmp_path(".sock")
    sock = UNIXServer.new(unix_path)
    fd = sock.fileno
    sock.autoclose = false

    @binder.create_inherited_fds("PUMA_INHERIT_0" => "#{fd}:unix://#{unix_path}")
    @binder.parse ["unix://#{unix_path}"], @log_writer

    assert_includes @log_writer.stdout.string, "* Inherited unix://#{unix_path}"
    assert @binder.unix_listener?(@binder.ios.first)

    client = UNIXSocket.new(unix_path)
    server_peer = @binder.ios.first.accept
    refute_nil server_peer
  ensure
    client&.close
    server_peer&.close
  end

  def test_parse_activates_tcp_socket
    skip_unless :unix

    port = UniquePort.call
    sock = Addrinfo.tcp("127.0.0.1", port).listen
    activate_sockets_on(@binder, sock)

    @binder.parse ["tcp://127.0.0.1:#{port}"], @log_writer

    stdout = @log_writer.stdout.string
    assert_includes stdout, "* Activated tcp://127.0.0.1:#{port}"
    refute_includes stdout, "Closing unused activated socket"
    assert_equal [port], @binder.connected_ports
  end

  def test_parse_activates_ssl_socket_and_redacts_log
    skip_unless :unix
    skip_unless :ssl

    port = UniquePort.call
    sock = Addrinfo.tcp("127.0.0.1", port).listen
    activate_sockets_on(@binder, sock)

    @binder.parse ["ssl://127.0.0.1:#{port}?#{ssl_query}"], @log_writer

    stdout = @log_writer.stdout.string
    assert_includes stdout, "* Activated ssl://127.0.0.1:#{port}"
    refute_includes stdout, ssl_query
    refute_includes stdout, "Closing unused activated socket"
    assert_kind_of Puma::MiniSSL::Server, @binder.ios.first
    assert_equal [port], @binder.connected_ports
  end

  def test_parse_activates_unix_socket_via_symlink_path
    skip_unless :unix
    skip_if :jruby

    Dir.mktmpdir("p", TmpPath::PUMA_TMPDIR) do |dir|
      base = File.realpath(dir)
      real_dir = File.join(base, "r")
      link_dir = File.join(base, "l")
      Dir.mkdir(real_dir)
      File.symlink(real_dir, link_dir)

      real_sock_path = File.join(real_dir, "s")
      link_sock_path = File.join(link_dir, "s")

      sock = Addrinfo.unix(real_sock_path).listen
      activate_sockets_on(@binder, sock)

      @binder.parse ["unix://#{link_sock_path}"], @log_writer

      stdout = @log_writer.stdout.string
      assert_includes stdout, "* Activated unix://#{link_sock_path}"
      refute_includes stdout, "Closing unused activated socket"
      assert @binder.unix_listener?(@binder.ios.first)
    end
  end

  def test_take_activated_socket_via_symlink_path
    skip_unless :unix

    Dir.mktmpdir("p", TmpPath::PUMA_TMPDIR) do |dir|
      base = File.realpath(dir)
      real_dir = File.join(base, "r")
      link_dir = File.join(base, "l")
      Dir.mkdir(real_dir)
      File.symlink(real_dir, link_dir)

      real_sock_path = File.join(real_dir, "ctl.sock")
      link_sock_path = File.join(link_dir, "ctl.sock")

      sock = Object.new
      @binder.activated_sockets[[:unix, real_sock_path]] = sock

      assert_equal [[:unix, real_sock_path], sock],
                   @binder.take_activated_socket("unix://#{link_sock_path}")
      assert_empty @binder.activated_sockets
    end
  end

  def test_create_activated_fds_ignores_wrong_pid_or_missing_fds
    assert_equal [], @binder.create_activated_fds({})
    assert_empty @binder.activated_sockets

    assert_equal [], @binder.create_activated_fds("LISTEN_FDS" => "1", "LISTEN_PID" => ($$ + 1).to_s)
    assert_empty @binder.activated_sockets
  end

  def test_create_activated_fds_multiple_sockets
    skip_unless :unix

    port1 = UniquePort.call
    port2 = UniquePort.call
    sock1 = Addrinfo.tcp("127.0.0.1", port1).listen
    sock2 = Addrinfo.tcp("127.0.0.1", port2).listen

    result = activate_sockets_on(@binder, sock1, sock2)

    assert_equal %w[LISTEN_FDS LISTEN_PID], result
    assert_equal 2, @binder.activated_sockets.size
    assert @binder.activated_sockets.key?([:tcp, "127.0.0.1", port1])
    assert @binder.activated_sockets.key?([:tcp, "127.0.0.1", port2])
  ensure
    @binder.activated_sockets.each_value { |s| s.close unless s.closed? }
  end

  def test_close_does_not_unlink_unix_socket_while_close_listeners_does
    skip_unless :unix

    unix_path = tmp_path(".sock")
    @binder.parse ["unix://#{unix_path}"], @log_writer
    assert File.socket?(unix_path)

    # Cluster workers call Binder#close on shutdown and must not unlink
    # the UNIX socket owned by the master process.
    @binder.close
    assert @binder.ios.all?(&:closed?)
    assert File.exist?(unix_path)

    @binder.close_listeners
    refute File.exist?(unix_path)
  end

  def test_unix_active_socket_collision_raises
    skip_unless :unix

    unix_path = tmp_path(".sock")
    existing = UNIXServer.new(unix_path)

    error = assert_raises(RuntimeError) { @binder.parse ["unix://#{unix_path}"], @log_writer }
    assert_equal "There is already a server bound to: #{unix_path}", error.message
    refute existing.closed?
    assert File.socket?(unix_path)
  ensure
    existing&.close
  end

  def test_unix_path_with_percent_encoded_spaces
    skip_unless :unix

    Dir.mktmpdir("p", TmpPath::PUMA_TMPDIR) do |dir|
      unix_path = File.join(dir, "puma test.sock")
      @binder.parse ["unix://#{unix_path.gsub(' ', '%20')}"], @log_writer

      assert File.socket?(unix_path)
      UNIXSocket.open(unix_path, &:close)
      @binder.close
    end
  end

  def test_parse_abstract_unix_socket
    skip_unless :aunix

    name = "puma_binder_test_#{$$}_#{object_id}"
    @binder.parse ["unix://@#{name}"], @log_writer

    assert_includes @log_writer.stdout.string, "unix://@#{name}"
    assert @binder.unix_listener?(@binder.ios.first)
    assert_empty @binder.unix_paths

    client = UNIXSocket.new("\0#{name}")
    server_peer = @binder.ios.first.accept
    refute_nil server_peer

    @binder.close_listeners
    assert @binder.ios.all?(&:closed?)
  ensure
    client&.close
    server_peer&.close
  end

  def test_explicit_ipv6_tcp_and_ssl_binds
    skip "IPv6 loopback not available" unless Socket.ip_address_list.any?(&:ipv6_loopback?)

    @binder.parse ["tcp://[::1]:0"], @log_writer
    tcp_port = @binder.connected_ports.first
    assert_match %r!http://\[::1\]:#{tcp_port}!, @log_writer.stdout.string
    TCPSocket.open("::1", tcp_port, &:close)

    if ::Puma::HAS_SSL
      @binder.parse ["ssl://[::1]:0?#{ssl_query}"], @log_writer
      ssl_port = @binder.connected_ports.last
      assert_match %r!ssl://\[::1\]:#{ssl_port}!, @log_writer.stdout.string
      refute_includes @log_writer.stdout.string, ssl_query
    end
  end

  def test_parse_unknown_scheme_logs_error_and_exits
    error = assert_raises(SystemExit) do
      @binder.parse ["http://127.0.0.1:0"], @log_writer
    end

    assert_equal 1, error.status
    assert_includes @log_writer.stderr.string, "Invalid URI: http://127.0.0.1:0"
    assert_empty @binder.ios
  end

  def test_take_activated_socket_invalid_uri_returns_nil
    assert_nil @binder.take_activated_socket(":::not a uri:::")
  end

  def test_log_url_redacts_ssl_query_case_insensitively
    assert_equal "ssl://127.0.0.1:9292", Puma::Binder.log_url("ssl://127.0.0.1:9292?key=secret")
    assert_equal "SSL://127.0.0.1:9292", Puma::Binder.log_url("SSL://127.0.0.1:9292?key=secret")
    assert_equal "tcp://127.0.0.1:9292?low_latency=true", Puma::Binder.log_url("tcp://127.0.0.1:9292?low_latency=true")
  end

  private

  def assert_activates_sockets(path: nil, port: nil, url: nil, sock: nil)
    hash = { "LISTEN_FDS" => 1, "LISTEN_PID" => $$ }
    @log_writer.instance_variable_set(:@debug, true)

    sock.autoclose = false
    @binder.instance_variable_set(:@sock_fd, sock.fileno)
    def @binder.socket_activation_fd(int); @sock_fd; end
    @result = @binder.create_activated_fds(hash)

    url = "[::]" if url == "::"
    ary = path ? [:unix, path] : [:tcp, url, port]

    assert_kind_of TCPServer, @binder.activated_sockets[ary]
    assert_match "Registered #{ary.join(":")} for activation from LISTEN_FDS", @log_writer.stdout.string
    assert_equal ["LISTEN_FDS", "LISTEN_PID"], @result
  ensure
    @binder.activated_sockets.each_value(&:close)
  end

  def assert_parsing_logs_uri(order = [:unix, :tcp])
    skip MSG_UNIX if order.include?(:unix) && !UNIX_SKT_EXIST
    skip_unless :ssl

    unix_path = tmp_path('.sock')
    prepared_paths = {
        ssl: "ssl://127.0.0.1:#{UniquePort.call}?#{ssl_query}",
        tcp: "tcp://127.0.0.1:#{UniquePort.call}",
        unix: "unix://#{unix_path}"
      }

    expected_logs = prepared_paths.dup.tap do |logs|
      logs[:ssl] = logs[:ssl].partition('?').first
      logs[:tcp] = logs[:tcp].gsub('tcp://', 'http://')
    end

    tested_paths = [prepared_paths[order[0]], prepared_paths[order[1]]]

    @binder.parse tested_paths, @log_writer
    stdout = @log_writer.stdout.string

    refute_includes stdout, ssl_query if order.include?(:ssl)
    order.each do |prot|
      assert_match expected_logs[prot], stdout
    end
  ensure
    @binder.close_listeners if order.include?(:unix) && UNIX_SKT_EXIST
  end
end

class TestBinderSingle < TestBinderBase
  def test_ssl_binder_sets_backlog
    skip_unless :ssl

    host = '127.0.0.1'
    port = UniquePort.call
    tcp_server = TCPServer.new(host, port)
    tcp_server.define_singleton_method(:listen) do |backlog|
      Thread.current[:backlog] = backlog
      super(backlog)
    end

    TCPServer.stub(:new, tcp_server) do
      @binder.parse ["ssl://#{host}:#{port}?#{ssl_query}&backlog=2048"], @log_writer
    end

    assert_equal 2048, Thread.current[:backlog]
  end

  def test_tcp_listener_eacces_includes_hint
    TCPServer.stub(:new, ->(*) { raise Errno::EACCES, 'bind(2) for "127.0.0.1" port 3000' }) do
      error = assert_raises(Errno::EACCES) { @binder.add_tcp_listener("127.0.0.1", 3000) }
      assert_equal(
        'Permission denied - bind(2) for "127.0.0.1" port 3000 (the port may be privileged or reserved by the OS)',
        error.message
      )
    end
  end

  def test_tcp_listener_localhost_eacces_appends_hint_once
    TCPServer.stub(:new, ->(*) { raise Errno::EACCES, 'bind(2) for "::1" port 3000' }) do
      error = assert_raises(Errno::EACCES) { @binder.add_tcp_listener("localhost", 3000) }
      assert_equal(
        'Permission denied - bind(2) for "::1" port 3000 (the port may be privileged or reserved by the OS)',
        error.message
      )
    end
  end

  def test_ssl_listener_eacces_includes_hint
    skip_unless :ssl

    TCPServer.stub(:new, ->(*) { raise Errno::EACCES, 'bind(2) for "127.0.0.1" port 3000' }) do
      error = assert_raises(Errno::EACCES) do
        @binder.parse ["ssl://127.0.0.1:3000?#{ssl_query}"], @log_writer
      end
      assert_equal(
        'Permission denied - bind(2) for "127.0.0.1" port 3000 (the port may be privileged or reserved by the OS)',
        error.message
      )
    end
  end

  def test_tcp_binder_sets_backlog
    host = "127.0.0.1"
    port = UniquePort.call
    tcp_server = TCPServer.new(host, port)
    observed_backlog = nil
    tcp_server.define_singleton_method(:listen) do |backlog|
      observed_backlog = backlog
      super(backlog)
    end

    TCPServer.stub(:new, tcp_server) do
      @binder.parse ["tcp://#{host}:#{port}?backlog=512"], @log_writer
    end

    assert_equal 512, observed_backlog
  end

  def test_unix_binder_sets_backlog
    skip_unless :unix

    unix_path = tmp_path(".sock")
    unix_server = UNIXServer.new(unix_path)
    observed_backlog = nil
    unix_server.define_singleton_method(:listen) do |backlog|
      observed_backlog = backlog
      super(backlog)
    end
    # Remove the file before parse so add_unix_listener does not treat our
    # stubbed UNIXServer as an active colliding listener.
    File.unlink(unix_path)

    UNIXServer.stub(:new, unix_server) do
      @binder.parse ["unix://#{unix_path}?backlog=256"], @log_writer
    end

    assert_equal 256, observed_backlog
  end

  def test_unix_mode_query_param
    skip_unless :unix

    unix_path = tmp_path(".sock")
    @binder.parse ["unix://#{unix_path}?mode=0660"], @log_writer

    assert_equal 0o660, File.stat(unix_path).mode & 0o777
  end

  def test_unix_umask_query_param
    skip_unless :unix

    unix_path = tmp_path(".sock")
    before_umask = File.umask
    @binder.parse ["unix://#{unix_path}?umask=0077"], @log_writer

    assert_equal 0, File.stat(unix_path).mode & 0o077
    assert_equal before_umask, File.umask
  end

  def test_parse_abstract_unix_socket_unsupported_raises
    skip_unless :unix

    Puma.stub(:abstract_unix_socket?, false) do
      error = assert_raises(RuntimeError) do
        @binder.parse ["unix://@unsupported_test"], @log_writer
      end
      assert_equal "OS does not support abstract UNIXSockets", error.message
    end
  end

  def test_parse_closes_unused_inherited_tcp_fd
    skip_if :windows

    sock = TCPServer.new("127.0.0.1", 0)
    port = sock.addr[1]
    fd = sock.fileno
    sock.autoclose = false

    @binder.create_inherited_fds("PUMA_INHERIT_0" => "#{fd}:tcp://127.0.0.1:#{port}")
    @binder.parse ["tcp://127.0.0.1:0"], @log_writer

    assert_includes @log_writer.stdout.string, "* Closing unused inherited connection: tcp://127.0.0.1:#{port}"
    assert_raises(Errno::EBADF) { sock.stat }
  ensure
    close_socket_if_open(sock)
  end

  def test_parse_closes_unused_inherited_ssl_fd_and_redacts_query
    skip_if :windows

    sock = TCPServer.new("127.0.0.1", 0)
    port = sock.addr[1]
    fd = sock.fileno
    sock.autoclose = false

    @binder.create_inherited_fds("PUMA_INHERIT_0" => "#{fd}:ssl://127.0.0.1:#{port}?key=secret.key&cert=secret.crt")
    @binder.parse ["tcp://127.0.0.1:0"], @log_writer

    stdout = @log_writer.stdout.string
    assert_includes stdout, "* Closing unused inherited connection: ssl://127.0.0.1:#{port}"
    refute_includes stdout, "secret.key"
    assert_raises(Errno::EBADF) { sock.stat }
  ensure
    close_socket_if_open(sock)
  end

  def test_parse_closes_and_unlinks_unused_inherited_unix_fd
    skip_unless :unix

    unix_path = tmp_path(".sock")
    sock = UNIXServer.new(unix_path)
    fd = sock.fileno
    sock.autoclose = false

    @binder.create_inherited_fds("PUMA_INHERIT_0" => "#{fd}:unix://#{unix_path}")
    @binder.parse ["tcp://127.0.0.1:0"], @log_writer

    assert_includes @log_writer.stdout.string, "* Closing unused inherited connection: unix://#{unix_path}"
    assert_raises(Errno::EBADF) { sock.stat }
    refute File.exist?(unix_path)
  ensure
    close_socket_if_open(sock)
  end
end

class TestBinderJRuby < TestBinderBase
  def test_binder_parses_jruby_ssl_options
    skip_unless :ssl

    cipher_suites = ['TLS_DHE_RSA_WITH_AES_128_CBC_SHA', 'TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256']

    @binder.parse ["ssl://0.0.0.0:8080?#{ssl_query}"], @log_writer

    assert_equal @keystore, ssl_context_for_binder.keystore
    assert_equal cipher_suites, ssl_context_for_binder.cipher_suites
    assert_equal cipher_suites, ssl_context_for_binder.ssl_cipher_list
  end

  def test_binder_parses_jruby_ssl_protocols_and_cipher_suites_options
    skip_unless :ssl

    keystore = File.expand_path "../ssl/keystore.jks", __FILE__
    cipher = "TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"
    ssl_query = "keystore=#{keystore}&keystore-pass=jruby_puma&cipher_suites=#{cipher}&protocols=TLSv1.3,TLSv1.2"

    @binder.parse ["ssl://0.0.0.0:8080?#{ssl_query}"], @log_writer

    assert_equal [ 'TLSv1.3', 'TLSv1.2' ], ssl_context_for_binder.protocols
    assert_equal [ cipher ], ssl_context_for_binder.cipher_suites
  end
end if ::Puma::IS_JRUBY

class TestBinderMRI < TestBinderBase
  def test_binder_parses_ssl_cipher_filter
    skip_unless :ssl

    ssl_cipher_filter = "AES@STRENGTH"

    @binder.parse ["ssl://0.0.0.0?#{ssl_query}&ssl_cipher_filter=#{ssl_cipher_filter}"], @log_writer

    assert_equal ssl_cipher_filter, ssl_context_for_binder.ssl_cipher_filter
  end

  # OpenSSL cipher strings use '+' to require both properties, as in
  # "AES+SHA". A bind query holds configuration values, not form data, so a
  # literal '+' must reach the SSL context unchanged.
  def test_binder_parses_ssl_cipher_filter_with_plus
    skip_unless :ssl

    ssl_cipher_filter = "!aNULL:AES+SHA"

    @binder.parse ["ssl://0.0.0.0?#{ssl_query}&ssl_cipher_filter=#{ssl_cipher_filter}"], @log_writer

    assert_equal ssl_cipher_filter, ssl_context_for_binder.ssl_cipher_filter
  end

  # The ssl_bind DSL builds a bind query that the Binder parses, so a '+' in
  # ssl_cipher_filter must survive that round trip too.
  def test_ssl_bind_keeps_plus_in_ssl_cipher_filter
    skip_unless :ssl

    ssl_cipher_filter = "!aNULL:AES+SHA"
    cert = File.expand_path "../ssl/cert_puma.pem", __FILE__
    key  = File.expand_path "../ssl/puma_keypair.pem", __FILE__

    config = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "0", {
        cert: cert,
        key: key,
        ssl_cipher_filter: ssl_cipher_filter,
        verify_mode: "none"
      }
    end
    config.clamp

    @binder.parse config.options[:binds], @log_writer

    assert_equal ssl_cipher_filter, ssl_context_for_binder.ssl_cipher_filter
  end

  def test_binder_raises_on_invalid_ssl_cipher_filter
    skip_if :jruby
    skip_unless :ssl

    assert_raises(Puma::MiniSSL::SSLError) do
      @binder.parse ["ssl://0.0.0.0?#{ssl_query}&ssl_cipher_filter=DEFAULT+!AES"], @log_writer
    end
  end

  def test_binder_allows_ssl_cipher_filter_that_leaves_only_tls1_3
    skip_if :jruby
    skip_unless :ssl
    skip('Requires TLSv1.3') unless Puma::MiniSSL::HAS_TLS1_3

    @binder.parse ["ssl://0.0.0.0?#{ssl_query}&ssl_cipher_filter=!ALL"], @log_writer

    assert_equal "!ALL", ssl_context_for_binder.ssl_cipher_filter
  end

  def test_binder_decodes_percent_escapes_in_ssl_cipher_filter
    skip_if :jruby
    skip_unless :ssl

    @binder.parse ["ssl://0.0.0.0?#{ssl_query}&ssl_cipher_filter=DEFAULT%20!AES%3AAES%2BSHA"], @log_writer

    assert_equal "DEFAULT !AES:AES+SHA", ssl_context_for_binder.ssl_cipher_filter
  end

  def test_ssl_bind_round_trips_spaces_and_plus_signs
    skip_if :jruby
    skip_unless :ssl

    values = {
      cert: "/a b/c+d.pem",
      key: "/a b/k+e y.pem",
      ca: "/a b/c+a.pem",
      key_password_command: "echo x y+z"
    }

    config = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "0", values.merge(verify_mode: "peer")
    end
    config.clamp

    query = URI.parse(config.options[:binds].first).query
    params = Puma::Util.parse_query query

    values.each { |name, value| assert_equal value, params[name.to_s] }
  end

  def test_binder_parses_ssl_ciphersuites
    skip_unless :ssl
    skip('Requires TLSv1.3') unless Puma::MiniSSL::HAS_TLS1_3

    ssl_ciphersuites = "TLS_AES_256_GCM_SHA384:TLS_AES_128_GCM_SHA256"

    @binder.parse ["ssl://0.0.0.0?#{ssl_query}&ssl_ciphersuites=#{ssl_ciphersuites}"], @log_writer

    assert_equal ssl_ciphersuites, ssl_context_for_binder.ssl_ciphersuites
  end

  def test_binder_raises_on_invalid_ssl_ciphersuites
    skip_if :jruby
    skip_unless :ssl
    skip('Requires TLSv1.3') unless Puma::MiniSSL::HAS_TLS1_3

    err = assert_raises(Puma::MiniSSL::SSLError) do
      @binder.parse ["ssl://0.0.0.0?#{ssl_query}&ssl_ciphersuites=TLS_BOGUS"], @log_writer
    end
    assert_includes err.message, "ssl_ciphersuites"
  end

  def test_binder_raises_on_empty_ssl_ciphersuites
    skip_if :jruby
    skip_unless :ssl
    skip('Requires TLSv1.3') unless Puma::MiniSSL::HAS_TLS1_3

    err = assert_raises(Puma::MiniSSL::SSLError) do
      @binder.parse ["ssl://0.0.0.0?#{ssl_query}&ssl_ciphersuites="], @log_writer
    end
    assert_includes err.message, "ssl_ciphersuites"
  end

  def test_binder_parses_ssl_groups
    skip_if :jruby
    skip_unless :ssl

    ssl_groups = "X25519:prime256v1"

    @binder.parse ["ssl://0.0.0.0?#{ssl_query}&ssl_groups=#{Puma::Util.escape(ssl_groups)}"], @log_writer

    assert_equal ssl_groups, ssl_context_for_binder.ssl_groups
  end

  def test_ssl_bind_round_trips_ssl_groups_array_and_special_chars
    skip_if :jruby
    skip_unless :ssl

    config = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "0", {
        cert: File.expand_path("../ssl/cert_puma.pem", __FILE__),
        key: File.expand_path("../ssl/puma_keypair.pem", __FILE__),
        ssl_groups: %w[X25519 prime256v1]
      }
    end
    config.clamp

    @binder.parse config.options[:binds], @log_writer
    assert_equal "X25519:prime256v1", ssl_context_for_binder.ssl_groups

    # OpenSSL 3.5 group syntax can include ?, /, *, and spaces; verify URI escaping preserves them.
    special = "?X25519MLKEM768:*X25519 / prime256v1"
    config2 = Puma::Configuration.new do |c|
      c.ssl_bind "0.0.0.0", "0", {
        cert: "cert",
        key: "key",
        ssl_groups: special
      }
    end
    config2.clamp

    query = URI.parse(config2.options[:binds].first).query
    params = Puma::Util.parse_query query
    assert_equal special, params["ssl_groups"]
  end

  def test_binder_raises_on_invalid_ssl_groups
    skip_if :jruby
    skip_unless :ssl

    assert_raises(Puma::MiniSSL::SSLError) do
      @binder.parse ["ssl://0.0.0.0?#{ssl_query}&ssl_groups=NOT_A_REAL_GROUP"], @log_writer
    end
  end

  def test_binder_raises_on_empty_ssl_groups
    skip_if :jruby
    skip_unless :ssl

    assert_raises(Puma::MiniSSL::SSLError) do
      @binder.parse ["ssl://0.0.0.0?#{ssl_query}&ssl_groups="], @log_writer
    end
  end

  def test_minissl_context_ssl_groups_setter
    skip_if :jruby
    skip_unless :ssl

    ctx = Puma::MiniSSL::Context.new
    assert_nil ctx.ssl_groups

    ctx.ssl_groups = "X25519:prime256v1"
    assert_equal "X25519:prime256v1", ctx.ssl_groups

    ctx.ssl_groups = %w[X25519 prime256v1]
    assert_equal "X25519:prime256v1", ctx.ssl_groups

    ctx.ssl_groups = nil
    assert_nil ctx.ssl_groups

    assert_raises(ArgumentError) { ctx.ssl_groups = 123 }
  end

  def test_binder_parses_ssl_verification_flags_one
    skip_unless :ssl

    input = "&verification_flags=TRUSTED_FIRST"

    @binder.parse ["ssl://0.0.0.0?#{ssl_query}#{input}"], @log_writer

    assert_equal 0x8000, ssl_context_for_binder.verification_flags
  end

  def test_binder_parses_ssl_verification_flags_multiple
    skip_unless :ssl

    input = "&verification_flags=TRUSTED_FIRST,NO_CHECK_TIME"

    @binder.parse ["ssl://0.0.0.0?#{ssl_query}#{input}"], @log_writer

    assert_equal 0x8000 | 0x200000, ssl_context_for_binder.verification_flags
  end

  def test_parse_ssl_store_pem_extraction
    skip_unless :ssl

    ssl_query # populates @cert and @key
    cert_pem = File.read(@cert)
    key_pem = File.read(@key)

    conf = Puma::Configuration.new do |c|
      c.ssl_bind "127.0.0.1", 0, cert_pem: cert_pem, key_pem: key_pem
    end
    conf.clamp

    binder = Puma::Binder.new(@log_writer, conf.options)
    binder.parse conf.options[:binds], @log_writer

    ctx = ssl_context_for_binder(binder)
    assert_equal cert_pem, ctx.cert_pem
    assert_equal key_pem, ctx.key_pem
  ensure
    binder&.close_listeners
  end
end unless ::Puma::IS_JRUBY

class TestBinderServerContract < PumaTest
  parallelize_me!

  include SSLHelper if ::Puma::HAS_SSL

  def teardown
    @server&.stop(true)
  end

  def test_server_binder_parse_tcp_serves_request_and_rack_env
    log_writer = Puma::LogWriter.strings
    conf = Puma::Configuration.new(max_threads: 4, workers: 0, log_writer: log_writer, date_header: false)
    conf.clamp
    received_env = nil
    app = ->(env) do
      received_env = env.dup
      [200, {}, ["ok"]]
    end

    @server = Puma::Server.new(app, nil, conf.options)
    @server.binder.parse ["tcp://127.0.0.1:0"], log_writer
    @server.run

    port = @server.connected_ports.first
    response = TCPSocket.open("127.0.0.1", port) do |sock|
      sock << "GET / HTTP/1.0\r\n\r\n"
      sock.read
    end

    assert_match(/\AHTTP\/1\.0 200 OK/, response)
    assert_nil received_env["HTTPS"]
    assert_equal "http", received_env["rack.url_scheme"]
    assert_equal true, received_env["rack.multithread"]
    assert_equal false, received_env["rack.multiprocess"]
    assert_equal log_writer.stderr, received_env["rack.errors"]
    assert_equal "", received_env["SCRIPT_NAME"]
  end

  def test_server_inherit_binder_preserves_custom_env_and_rack_flags
    log_writer = Puma::LogWriter.strings
    conf = Puma::Configuration.new(
      max_threads: 1,
      workers: 2,
      rack_url_scheme: "https",
      log_writer: log_writer,
      date_header: false
    )
    conf.clamp
    received_env = nil
    app = ->(env) do
      received_env = env.dup
      [200, {}, ["ok"]]
    end

    binder = Puma::Binder.new(log_writer, conf.options, env: { "SCRIPT_NAME" => "/api" })
    binder.parse ["tcp://127.0.0.1:0"], log_writer

    @server = Puma::Server.new(app, nil, conf.options)
    @server.inherit_binder(binder)
    @server.run

    port = @server.connected_ports.first
    response = TCPSocket.open("127.0.0.1", port) do |sock|
      sock << "GET / HTTP/1.0\r\n\r\n"
      sock.read
    end

    assert_match(/\AHTTP\/1\.0 200 OK/, response)
    assert_equal false, received_env["rack.multithread"]
    assert_equal true, received_env["rack.multiprocess"]
    assert_equal "https", received_env["rack.url_scheme"]
    assert_equal "/api", received_env["SCRIPT_NAME"]
  end

  def test_server_binder_parse_ssl_serves_https_rack_env
    skip_unless :ssl

    require "openssl"
    log_writer = Puma::LogWriter.strings
    conf = Puma::Configuration.new(max_threads: 2, workers: 0, log_writer: log_writer, date_header: false)
    conf.clamp
    received_env = nil
    app = ->(env) do
      received_env = env.dup
      [200, {}, ["ok"]]
    end

    @server = Puma::Server.new(app, nil, conf.options)
    @server.binder.parse ["ssl://127.0.0.1:0?#{ssl_query}"], log_writer
    @server.run

    port = @server.connected_ports.first
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
    response = TCPSocket.open("127.0.0.1", port) do |tcp|
      ssl = OpenSSL::SSL::SSLSocket.new(tcp, ctx)
      ssl.sync_close = true
      ssl.connect
      ssl << "GET / HTTP/1.0\r\n\r\n"
      ssl.read
    end

    assert_match(/\AHTTP\/1\.0 200 OK/, response)
    assert_equal "https", received_env["HTTPS"]
    assert_equal "https", received_env["rack.url_scheme"]
    assert_equal log_writer.stderr, received_env["rack.errors"]
  end

  def test_bind_proxy_protocol_v1_tcp
    conf = Puma::Configuration.new.tap(&:clamp)
    binder = Puma::Binder.new(Puma::LogWriter.strings, conf.options)
    binder.parse ["tcp://127.0.0.1:0?proxy_protocol=v1", "tcp://127.0.0.1:0"]
    assert_equal :v1, binder.proxy_protocols[binder.ios[0]]
    assert_nil binder.proxy_protocols[binder.ios[1]]
  ensure
    binder&.close
  end

  def test_bind_proxy_protocol_invalid
    conf = Puma::Configuration.new.tap(&:clamp)
    binder = Puma::Binder.new(Puma::LogWriter.strings, conf.options)
    err = assert_raises(RuntimeError) do
      binder.parse ["tcp://127.0.0.1:0?proxy_protocol=v2"]
    end
    assert_match(/Invalid value for proxy_protocol/, err.message)
  ensure
    binder&.close
  end

  def test_bind_proxy_protocol_v1_per_listener_server
    log_writer = Puma::LogWriter.strings
    conf = Puma::Configuration.new(max_threads: 2, workers: 0, log_writer: log_writer)
    conf.clamp
    app = ->(env) { [200, {}, [env["REMOTE_ADDR"]]] }

    @server = Puma::Server.new(app, nil, conf.options)
    @server.binder.parse ["tcp://127.0.0.1:0?proxy_protocol=v1", "tcp://127.0.0.1:0"], log_writer
    @server.run

    proxy_port, plain_port = @server.connected_ports

    # Listener with proxy_protocol=v1 parses PROXY v1 header
    resp_proxy = TCPSocket.open("127.0.0.1", proxy_port) do |s|
      s << "PROXY TCP4 1.2.3.4 5.6.7.8 10000 80\r\nGET / HTTP/1.0\r\n\r\n"
      s.read
    end
    assert_match(/\AHTTP\/1\.0 200 OK/, resp_proxy)
    assert_equal "1.2.3.4", resp_proxy.split("\r\n\r\n", 2).last

    # Listener with proxy_protocol=v1 is permissive by default (falls back to plain HTTP)
    resp_fallback = TCPSocket.open("127.0.0.1", proxy_port) do |s|
      s << "GET / HTTP/1.0\r\n\r\n"
      s.read
    end
    assert_match(/\AHTTP\/1\.0 200 OK/, resp_fallback)
    assert_equal "127.0.0.1", resp_fallback.split("\r\n\r\n", 2).last

    # Listener without proxy_protocol does not parse PROXY v1 header
    resp_plain = TCPSocket.open("127.0.0.1", plain_port) do |s|
      s << "PROXY TCP4 1.2.3.4 5.6.7.8 10000 80\r\nGET / HTTP/1.0\r\n\r\n"
      s.read
    end
    assert_match(/\AHTTP\/1\.[01] 400 Bad Request/, resp_plain)
  end
end
