# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/test_puma/puma_socket"
require_relative "helpers/test_puma/shutdown_requests"
require "puma/events"
require "puma/server"
require "nio"

class PumaServerTestBase < PumaTest
  include TestPuma
  include TestPuma::PumaSocket
  include TestPuma::ShutdownRequests

  STATUS_CODES = ::Puma::HTTP_STATUS_CODES

  HOST = HOST4

  def setup
    @host = HOST
    @app = ->(env) { [200, {}, [env['rack.url_scheme']]] }

    @log_writer = Puma::LogWriter.strings
    @events = Puma::Events.new
    @tracked_clients = []
    @server = Puma::Server.new @app, @events, {log_writer: @log_writer, date_header: false}
  end

  def teardown
    @server.stop(true)
    leaked = @tracked_clients.reject { |c| c.closed? || c.hijacked }
    assert_empty leaked, "Leaked open Puma::Client(s) after server.stop(true): #{leaked.map(&:inspect).join(', ')}"
  end

  def server_run(**options, &block)
    options[:log_writer]  ||= @log_writer
    options[:min_threads] ||= 1
    options[:date_header] ||= false
    @server = Puma::Server.new block || @app, @events, options
    tracked = @tracked_clients
    @server.singleton_class.prepend(Module.new do
      define_method(:new_client) do |*args|
        client = super(*args)
        tracked << client
        client
      end
    end)
    @bind_port = (@server.add_tcp_listener @host, 0).addr[1]
    @server.run
  ensure
    @pool = @server.instance_variable_get(:@thread_pool)
  end
end

class TestPumaServerClock < PumaServerTestBase
  def test_cached_date_header_reuses_within_second_and_updates_next_second
    sec = 1_700_000_000
    Process.stub(:clock_gettime, ->(_clock, _unit = :float_second) { sec }) do
      first = @server.send(:cached_date_header)
      second = @server.send(:cached_date_header)
      assert_same first, second
      assert_equal "date: #{Time.at(sec).utc.httpdate}\r\n", first

      sec += 1
      third = @server.send(:cached_date_header)
      refute_same first, third
      assert_equal "date: #{Time.at(sec).utc.httpdate}\r\n", third
    end
  end

  def test_shutdown_body_timeout_bounds_many_streamed_chunked_bodies
    chunk_size = Puma::Const::CHUNK_SIZE
    chunk = "#{chunk_size.to_s(16)}\r\n#{'a' * chunk_size}\r\n"
    headers = "POST / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n"
    assert_shared_shutdown_body_cutoff("#{headers}\r\n", chunk)

    server_thread = server_run(first_data_timeout: 10, shutdown_body_timeout: 0) { [204, {}, []] }
    sockets = Array.new(4) { send_http "#{headers}Expect: 100-continue\r\n\r\n" }
    sockets.each do |socket|
      assert_equal "HTTP/1.1 100 Continue", socket.read_response.status
    end

    streaming = Queue.new
    streamers = sockets.map do |socket|
      Thread.new do
        socket.write chunk
        streaming << true
        loop { socket.write chunk }
      rescue IOError, SystemCallError
      end
    end

    Timeout.timeout(5) { sockets.size.times { streaming.pop } }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @server.stop

    assert server_thread.join(3), "server did not stop while chunked bodies were streamed"
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1.5
  ensure
    streamers&.each(&:kill)
    sockets&.each do |socket|
      socket.close
    rescue IOError, SystemCallError
    end
  end

  private def assert_shared_shutdown_body_cutoff(request, chunk)
    server = Puma::Server.new(@app, @events, log_writer: @log_writer, shutdown_body_timeout: 0.25)
    queued = []
    server.instance_variable_set(:@thread_pool, queued)

    clients = []
    2.times do
      io = StringIO.new
      io.write request
      io.rewind
      io.define_singleton_method(:to_io) { self }
      io.define_singleton_method(:wait_readable) { |_| !eof? }
      client = Puma::Client.new(io, {"REMOTE_ADDR" => HOST.ip})
      client.supported_http_methods = :any
      clients << client
      refute client.try_to_finish
      io.string << chunk << "0\r\n\r\n"
    end
    early, late = clients

    clock_gettime = Process.method(:clock_gettime)
    test_thread = Thread.current
    now = 0.0
    clock = lambda do |*args|
      Thread.current == test_thread && args == [Process::CLOCK_MONOTONIC] ? now : clock_gettime.call(*args)
    end
    Process.stub(:clock_gettime, clock) do
      server.stop
      now = 0.75
      assert server.send(:reactor_wakeup, early)
      assert_equal [early], queued

      now = 1.5
      assert server.send(:reactor_wakeup, late)
      assert_equal [early], queued, "late upload was accepted after the shared shutdown cutoff"
      assert_predicate late.io, :closed?
      assert_includes late.io.string, "HTTP/1.1 408 Request Timeout"
    end
  ensure
    clients&.each(&:close)
  end
end

class TestPumaServer < PumaServerTestBase
  parallelize_me!

  def test_empty_body_rack_input_is_deprecated
    skip "Rack 3.1 or later" if defined?(::Rack) && Gem::Version.new(::Rack.release) < Gem::Version.new("3.1.0")
    input = nil
    server_run do |env|
      input = env["rack.input"]
      [200, {}, ["ok"]]
    end
    send_http_read_response GET_11
    assert_same Puma::Client::DeprecatedEmptyBody, input
  end

  def test_nil_rack_input_on_empty_body_is_default_in_v9
    refute_operator Gem::Version.new(Puma::Const::PUMA_VERSION), :>=, Gem::Version.new("9"),
      "Default nil_rack_input_on_empty_body to true under Rack 3.1+, and raise when it is set to false"
  end

  def test_allow_underscore_headers_defaults_to_true_when_option_is_absent
    defaults = Puma::Configuration::DEFAULTS.dup
    defaults.delete(:allow_underscore_headers)
    options = Puma::UserFileDefaultOptions.new({log_writer: @log_writer}, defaults)
    server = Puma::Server.new @app, @events, options

    assert_equal true, server.instance_variable_get(:@allow_underscore_headers)
  ensure
    server&.stop(true)
  end

  # Subclasses the default parser and marks each env it fills,
  # so a test can tell which parser handled a request.
  class MarkingHttpParser < Puma::HttpParser
    def initialize(tag = "marking")
      super()
      @tag = tag
    end

    def execute(env, data, start)
      nread = super
      env["puma.test.http_parser"] = @tag
      nread
    end
  end

  def test_http_parser_option_parses_with_the_given_class
    server_run(http_parser: MarkingHttpParser) do |env|
      [200, {}, [env["puma.test.http_parser"].to_s]]
    end

    assert_equal "marking", send_http_read_body(GET_11)
  end

  def test_http_parser_option_parses_with_a_callable_factory
    server_run(http_parser: -> { MarkingHttpParser.new("factory") }) do |env|
      [200, {}, [env["puma.test.http_parser"].to_s]]
    end

    assert_equal "factory", send_http_read_body(GET_11)
  end

  def test_http_parser_option_defaults_to_puma_http_parser
    server_run do |env|
      [200, {}, [env["puma.test.http_parser"].to_s]]
    end

    assert_equal "", send_http_read_body(GET_11)
  end

  def test_http10_req_to_http10_resp
    server_run do |env|
      [200, {}, [env["SERVER_PROTOCOL"]]]
    end
    response = send_http_read_response GET_10
    assert_equal "HTTP/1.0 200 OK", response.status
    assert_equal "HTTP/1.0"       , response.body
  end

  def test_http11_req_to_http11_resp
    server_run do |env|
      [200, {}, [env["SERVER_PROTOCOL"]]]
    end
    response = send_http_read_response GET_11
    assert_equal "HTTP/1.1 200 OK", response.status
    assert_equal "HTTP/1.1"       , response.body
  end

  def test_streaming_body
    queue = Queue.new
    server_run do |env|
      body = lambda do |stream|
        stream.syswrite "Hello World"
        stream.close
        queue << true
      end

      [200, {}, body]
    end

    socket = send_http "GET / HTTP/1.0\r\nConnection: close\r\n\r\n"

    queue.pop

    assert_equal "Hello World", socket.read_body
  end

  def test_file_body_without_read
    file = tempfile_create("enumerable_body", "first\nsecond\n")
    file.singleton_class.undef_method(:read)
    server_run { [200, {}, file] }

    response = send_http_read_response
    assert_equal "HTTP/1.1 200 OK", response.status
    assert_equal "first\nsecond\n", response.body
  end

  def test_file_body_without_size_or_path
    file = tempfile_create("unsized_body", "first\nsecond\n")
    file.singleton_class.undef_method(:size, :to_path)
    server_run { [200, {}, file] }

    response = send_http_read_response
    assert_equal "HTTP/1.1 200 OK", response.status
    assert_equal "first\nsecond\n", response.decode_body
  end

  # Older Rubies may only read 16k, maybe OS dependent
  def test_request_body_small
    data = nil

    server_run do |env|
      data = env['rack.input'].read
      [200, {}, [env['rack.input'].to_s]]
    end

    small_body = 'x' * 15 * 1_024

    small_body_bytes = small_body.bytesize

    socket = send_http "PUT / HTTP/1.0\r\n" \
      "Content-Length: #{small_body_bytes}\r\n\r\n" \
      "#{small_body}"

    assert_includes socket.read_response, 'StringIO'

    assert_equal small_body_bytes, data.bytesize
    assert_equal small_body, data
    # below intermitttently fails on GitHub Actions, may work locally
    # assert_equal 0, @server.stats[:reactor_max]
  end

  def test_request_body_large
    data = nil

    server_run do |env|
      data = env['rack.input'].read
      [200, {}, [env['rack.input'].to_s]]
    end

    large_body = 'x' * 70 * 1_024

    large_body_bytes = large_body.bytesize

    socket = send_http "PUT / HTTP/1.0\r\n" \
      "Content-Length: #{large_body_bytes}\r\n\r\n" \
      "#{large_body}"

    assert_includes socket.read_response, 'StringIO'

    assert_equal large_body_bytes, data.bytesize
    assert_equal large_body, data
    # below intermitttently fails on GitHub Actions, may work locally
    # assert_equal 0, @server.stats[:reactor_max]
  end

  def send_partial_http(*fragments)
    index = @tracked_clients.size
    socket = new_socket
    sent = 0
    fragments.each do |fragment|
      socket << fragment
      sent += fragment.bytesize
      wait_for_bytes_read(sent, index)
    end
    socket
  end

  def wait_for_bytes_read(count, index = 0)
    wait_until("Puma to read #{count} bytes", timeout: 5) do
      client = @tracked_clients[index]
      client && client.bytes_read >= count
    end
  end

  def test_puma_socket
    body = "HTTP/1.1 750 Upgraded to Awesome\r\nDone: Yep!\r\n\r\n"
    server_run do |env|
      io = env['puma.socket']
      io.syswrite body
      io.close
      [-1, {}, []]
    end

    data = send_http_read_response "PUT / HTTP/1.0\r\n\r\nHello"

    assert_equal body, data
  end

  def test_connection_closed
    checking = false
    server_run do |env|
      checking = true
      closed = env["puma.connection_closed?"].call
      checking = false
      [200, {}, [closed.to_s]]
    end
    socket = new_socket
    client_port = socket.local_address.ip_port
    @server.define_singleton_method(:closed_socket?) do |server_socket, **|
      checking && server_socket.to_io.remote_address.ip_port == client_port
    rescue SystemCallError
      false
    end

    socket.send_http GET_10

    assert_equal "true", socket.read_body
  end

  def test_closed_socket_nil_tcp_info_state
    skip "TCP_INFO not supported" unless Socket.const_defined?(:TCP_INFO) && Socket.const_defined?(:IPPROTO_TCP)

    tcp_server = TCPServer.new(@host, 0)
    client = TCPSocket.new(@host, tcp_server.addr[1])
    accepted = tcp_server.accept

    empty_opt = Socket::Option.new(Socket::AF_INET, Socket::IPPROTO_TCP, Socket::TCP_INFO, "")
    getsockopt_calls = 0
    accepted.define_singleton_method(:getsockopt) do |*_args|
      getsockopt_calls += 1
      empty_opt
    end

    refute @server.closed_socket?(accepted)
    assert_equal 1, getsockopt_calls
    assert_includes @log_writer.stdout.string, "WARNING:"

    # Precheck is disabled after empty TCP_INFO, so subsequent calls return false without retrying or re-logging
    refute @server.closed_socket?(accepted)
    assert_equal 1, getsockopt_calls
    assert_equal 1, @log_writer.stdout.string.lines.count { |l| l.include?("WARNING:") }
  ensure
    accepted&.close
    client&.close
    tcp_server&.close
  end

  def test_connection_closed_real_socket
    skip "TCP_INFO not supported" unless Puma::IS_LINUX && Socket.const_defined?(:TCP_INFO) && Socket.const_defined?(:IPPROTO_TCP)

    closed_by_client, results = Queue.new, Queue.new
    server_run do |env|
      results << env["puma.connection_closed?"].call
      closed_by_client.pop
      results << poll_until(timeout: 2) { env["puma.connection_closed?"].call }
      [200, {}, ["ok"]]
    end
    socket = send_http GET_11
    refute results.pop
    socket.close
    closed_by_client << true
    assert results.pop
  ensure
    closed_by_client&.push true
  end

  def test_early_hints_are_ignored_if_connection_lost

    server_run(early_hints: true) do |env|
      env['rack.early_hints'].call("Link" => "</script.js>; rel=preload")
      [200, { "X-Hello" => "World" }, ["Hello world!"]]
    end

    def @server.fast_write_str(*args)
      raise Puma::ConnectionError
    end

    # This request will cause the server to try and send early hints
    socket = send_http "HEAD / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"
    Timeout.timeout(5) { socket.read }

    # Expect no errors in stderr
    assert @log_writer.stderr.pos.zero?, "Server didn't swallow the connection error"
  end

  def test_eof_on_connection_close_is_not_logged_as_an_error
    server_run

    new_socket.close # Make a connection and close without writing

    @server.stop(true)
    stderr = @log_writer.stderr.string
    assert stderr.empty?, "Expected stderr from server to be empty but it was #{stderr.inspect}"
  end

  def test_status_hook_fires_when_server_changes_states

    states = []

    @events.register(:state) { |s| states << s }

    server_run { [200, {}, [""]] }

    _ = send_http_read_response "HEAD / HTTP/1.0\r\n\r\n"

    assert_equal [:booting, :running], states

    @server.stop(true)

    assert_equal [:booting, :running, :stop, :done], states
  end

  def test_timeout_in_data_phase(**options)
    server_run(first_data_timeout: 1, **options)

    socket = send_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\n"

    socket << "Hello" unless socket.wait_readable(1.15)

    response = socket.read_response

    # Request Timeout
    assert_equal "HTTP/1.1 408 #{STATUS_CODES[408]}", response.status
  end

  def test_timeout_data_no_queue
    test_timeout_in_data_phase(queue_requests: false)
  end

  # A request whose headers cannot be parsed is completed by the reactor while
  # the connection is parked there, and the error response is written from
  # inside reactor_wakeup. The write must not wait for a client that is not
  # reading.
  def test_error_response_in_reactor_does_not_wait_for_a_client_that_is_not_reading
    skip_unless :unix

    pool = []
    @server.instance_variable_set :@thread_pool, pool

    rd, wr = UNIXSocket.pair
    rd.define_singleton_method(:peeraddr) { ["AF_INET", 80, "127.0.0.1", "127.0.0.1"] }
    client = Puma::Client.new rd, {}
    client.supported_http_methods = @server.instance_variable_get(:@supported_http_methods)

    filler = "x" * 65_536
    loop { break if rd.write_nonblock(filler, exception: false) == :wait_writable }

    wr.syswrite "GET / HTTP/1.1\r\nHost: test.com\r\nBad Header: x\r\n\r\n"

    thread = Thread.new do
      begin
        @server.send :reactor_wakeup, client
      rescue EOFError, Puma::ConnectionError
        :closed
      end
    end

    assert thread.join(2), "writing the error response blocked for more than 2 s " \
      "while the client was not reading, so nothing else on that thread could run"
  ensure
    # Let a still-blocked write finish, then clean up.
    if wr && !wr.closed?
      loop { break if wr.read_nonblock(65_536, exception: false) == :wait_readable }
    end
    thread&.join(3)
    thread&.kill
    wr&.close
    rd&.close
  end

  def test_reactor_wakeup_closes_client_when_thread_pool_rejects_it
    skip_unless :unix

    pool = Object.new
    pool.define_singleton_method(:<<) { |_| raise "Unable to add work while shutting down" }
    @server.instance_variable_set :@thread_pool, pool

    rd, wr = UNIXSocket.pair
    rd.define_singleton_method(:peeraddr) { ["AF_INET", 80, "127.0.0.1", "127.0.0.1"] }
    client = Puma::Client.new rd, {}
    client.supported_http_methods = @server.instance_variable_get(:@supported_http_methods)

    wr.syswrite "GET / HTTP/1.1\r\nHost: test.com\r\n\r\n"

    assert_equal true, @server.send(:reactor_wakeup, client)
    assert rd.closed?
  ensure
    wr&.close
    rd&.close
  end

  def test_reactor_wakeup_keeps_client_queued_when_thread_spawn_fails
    skip_unless :unix

    queued = []
    pool = Object.new
    pool.define_singleton_method(:<<) { |c| queued << c; raise ThreadError, "can't create Thread" }
    @server.instance_variable_set :@thread_pool, pool

    rd, wr = UNIXSocket.pair
    rd.define_singleton_method(:peeraddr) { ["AF_INET", 80, "127.0.0.1", "127.0.0.1"] }
    client = Puma::Client.new rd, {}
    client.supported_http_methods = @server.instance_variable_get(:@supported_http_methods)

    wr.syswrite "GET / HTTP/1.1\r\nHost: test.com\r\nBad Header: x\r\n\r\n"

    assert_equal true, @server.send(:reactor_wakeup, client)
    assert_equal [client], queued
    refute rd.closed?
  ensure
    wr&.close
    rd&.close
  end

  # https://github.com/puma/puma/issues/2574
  def test_no_timeout_after_data_received
    @server.instance_variable_set(:@first_data_timeout, 1)
    server_run

    socket = send_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 11\r\n\r\n"
    sleep 0.5

    socket << "hello"
    sleep 0.5
    socket << "world"
    sleep 0.5
    socket << "!"

    response = socket.read_response

    assert_equal "HTTP/1.1 200 OK", response.status
  end

  def test_timeout_when_headers_dripped_past_first_data_timeout(**options)
    server_run(first_data_timeout: 1, **options)

    socket = send_http "GET / HTTP/1.1\r\nHost: test.com\r\nX-Drip: "
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    closed = false
    8.times do
      sleep 0.4
      begin
        socket << "a"
      rescue SystemCallError, IOError
        closed = true
        break
      end
      if socket.wait_readable(0)
        closed = true
        break
      end
    end

    assert closed, "connection still open after dripping headers for 3.2 s with first_data_timeout 1"
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, 2.5
  end

  def test_timeout_when_headers_dripped_no_queue
    test_timeout_when_headers_dripped_past_first_data_timeout(queue_requests: false)
  end

  def test_no_timeout_after_data_received_no_queue
    @server = Puma::Server.new @app, @events, {log_writer: @log_writer, queue_requests: false, date_header: false}
    test_no_timeout_after_data_received
  end

  def test_idle_timeout_before_first_request
    server_run(idle_timeout: 1)

    assert @server.thread.join(2.15), "server did not stop after the idle timeout"
    assert @server.shutting_down?

    assert_raises Errno::ECONNREFUSED do
      send_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 12\r\n\r\n"
    end
  end

  def test_idle_timeout_before_first_request_data
    server_run(idle_timeout: 1)

    socket = send_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 12\r\n\r\n"

    sleep 1.15

    socket << "hello world!"

    response = socket.read_response

    assert_equal "HTTP/1.1 200 OK", response.status
  end

  def test_idle_timeout_between_first_request_data
    server_run(idle_timeout: 1)

    socket = send_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 12\r\n\r\n"

    socket << "hello"

    sleep 1.15

    socket << " world!"

    response = socket.read_response

    assert_equal "HTTP/1.1 200 OK", response.status
  end

  def test_idle_timeout_after_first_request
    server_run(idle_timeout: 1)

    socket = send_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 12\r\n\r\n"

    socket << "hello world!"

    response = socket.read_response

    assert_equal "HTTP/1.1 200 OK", response.status

    assert @server.thread.join(2.15), "server did not stop after the idle timeout"
    assert @server.shutting_down?

    assert socket.wait_readable(1), 'Unexpected timeout'
    assert_raises Errno::ECONNREFUSED do
      send_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 12\r\n\r\n"
    end
  end

  def test_idle_timeout_between_request_data
    server_run(idle_timeout: 1)

    socket = send_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 12\r\n\r\n"

    socket << "hello world!"

    response = socket.read_response

    assert_equal "HTTP/1.1 200 OK", response.status

    sleep 0.5

    socket = send_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 12\r\n\r\n"

    socket << "hello"

    sleep 1.15

    socket << " world!"

    response = socket.read_response

    assert_equal "HTTP/1.1 200 OK", response.status

    assert @server.thread.join(2.15), "server did not stop after the idle timeout"
    assert @server.shutting_down?

    assert socket.wait_readable(1), 'Unexpected timeout'
    assert_raises Errno::ECONNREFUSED do
      send_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 12\r\n\r\n"
    end
  end

  def test_idle_timeout_between_requests
    server_run(idle_timeout: 1)

    socket = send_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 12\r\n\r\n"

    socket << "hello world!"

    response = socket.read_response

    assert_equal "HTTP/1.1 200 OK", response.status

    sleep 0.5

    socket = send_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 12\r\n\r\n"

    socket << "hello world!"

    response = socket.read_response

    assert_equal "HTTP/1.1 200 OK", response.status

    assert @server.thread.join(2.15), "server did not stop after the idle timeout"
    assert @server.shutting_down?

    assert socket.wait_readable(1), 'Unexpected timeout'
    assert_raises Errno::ECONNREFUSED do
      send_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 12\r\n\r\n"
    end
  end

  def test_idle_timeout_while_request_running
    started = Queue.new
    finish = Queue.new

    server_run(idle_timeout: 1) do |_env|
      started << true
      finish.pop
      [200, {}, ["ok"]]
    end

    socket = send_http "GET / HTTP/1.1\r\nHost: test.com\r\n\r\n"
    started.pop

    sleep 1.5
    refute @server.shutting_down?, "Server should not shut down while a request is running"

    finish << true
    response = socket.read_response
    assert_equal "HTTP/1.1 200 OK", response.status

    assert @server.thread.join(2.5), "server did not stop after the idle timeout"
    assert @server.shutting_down?

    assert_raises Errno::ECONNREFUSED do
      send_http "GET / HTTP/1.1\r\nHost: test.com\r\n\r\n"
    end
  end

  def test_chunked_body_uses_stringio_for_small_bodies
    body_class = nil
    server_run { |env|
      input = env['rack.input']
      body_class = input.class
      [200, {}, [""]]
    }

    response = send_http_read_response "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nh\r\n4\r\nello\r\n0\r\n\r\n"

    assert_equal "HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-length: 0\r\n\r\n", response
    assert_equal StringIO, body_class
  end

  def test_chunked_body_moves_to_tempfile_past_max_body
    body_class = nil
    body = nil
    content_length = nil
    server_run { |env|
      input = env['rack.input']
      body_class = input.class
      body = input.read
      content_length = env['CONTENT_LENGTH']
      [200, {}, [""]]
    }

    request_body = "a" * (Puma::Const::MAX_BODY + 1)
    chunks = request_body.scan(/.{1,#{Puma::Const::MAX_BODY / 2 + 1}}/m)
    encoded = chunks.map { |c| "#{c.bytesize.to_s(16)}\r\n#{c}\r\n" }.join
    response = send_http_read_response "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n" \
      "Transfer-Encoding: chunked\r\n\r\n#{encoded}0\r\n\r\n"

    assert_equal "HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-length: 0\r\n\r\n", response
    assert_equal File, body_class
    assert_equal request_body, body
    assert_equal request_body.bytesize.to_s, content_length
  end

  # See also test_chunked_keep_alive_two_back_to_back
  def test_two_back_to_back_chunked_have_different_tempfile
    body = nil
    content_length = nil
    transfer_encoding = nil
    req_body_path = nil
    server_run { |env|
      io = env['rack.input']
      req_body_path = io.path
      body = io.read
      content_length = env['CONTENT_LENGTH']
      transfer_encoding = env['HTTP_TRANSFER_ENCODING']
      [200, {}, [""]]
    }

    request_body = "a" * (Puma::Const::MAX_BODY + 1)
    chunks = request_body.scan(/.{1,#{Puma::Const::MAX_BODY / 2 + 1}}/m)
    encoded = chunks.map { |c| "#{c.bytesize.to_s(16)}\r\n#{c}\r\n" }.join
    chunked_req = "GET / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n\r\n#{encoded}0\r\n\r\n"

    skt = send_http chunked_req

    response = skt.read_response
    path1 = req_body_path

    assert_equal "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n", response
    assert_equal request_body, body
    assert_equal (Puma::Const::MAX_BODY + 1).to_s, content_length
    assert_nil transfer_encoding

    skt << chunked_req
    response = skt.read_response
    path2 = req_body_path

    # same as above
    assert_equal "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n", response
    assert_equal request_body, body
    assert_equal (Puma::Const::MAX_BODY + 1).to_s, content_length
    assert_nil transfer_encoding

    refute_equal path1, path2
  end

  def test_chunked_request_invalid_extension_header_length
    body = nil
    server_run(environment: :production) { |env|
      body = env['rack.input'].read
      [200, {}, [body]]
    }

    max_chunk_header_size = Puma::Client::MAX_CHUNK_HEADER_SIZE

    # send valid request except for extension_header larger than limit
    header = "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n"
    response = send_http_read_response "#{header}1;t=#{'x' * (max_chunk_header_size + 2)}\r\n1\r\nh\r\n4\r\nello\r\n0\r\n\r\n"

    assert_equal "HTTP/1.1 400 Bad Request\r\nconnection: close\r\ncontent-length: 0\r\n\r\n", response
  end

  def test_chunked_request_invalid_extension_header_length_split
    body = nil
    server_run(environment: :production) { |env|
      body = env['rack.input'].read
      [200, {}, [""]]
    }

    header = "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n1;"
    junk = "*" * (Puma::Client::MAX_CHUNK_HEADER_SIZE / 4)
    socket = send_partial_http(header, junk, junk, junk)
    socket << junk

    assert_equal "HTTP/1.1 400 Bad Request\r\nconnection: close\r\ncontent-length: 0\r\n\r\n", socket.read_response
    assert_nil body
  end

  def test_chunked_request_rejects_invalid_chunk_data_terminator_when_split_across_reads
    server_run { |env|
      env['rack.input'].read
      [200, {}, [""]]
    }

    header = "PUT /path HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n"

    cases = [
      ["delivered in one read", "5\r\nhelloXX0\r\n\r\n", nil],
      ["split inside the chunk data", "5\r\nhel", "loXX0\r\n\r\n"],
      ["split right after the chunk data", "5\r\nhello", "XX0\r\n\r\n"],
      ["one-byte chunk split after its data", "1\r\na", "XX0\r\n\r\n"],
    ]

    cases.each do |label, part1, part2|
      socket = send_partial_http "#{header}#{part1}"
      socket << part2 if part2
      response = socket.read_response

      assert_match %r{\AHTTP/1\.1 400 }, response,
        "#{label}: chunk data must be followed by CRLF"
    end

    data = "A" * (Puma::Const::CHUNK_SIZE + 1)
    socket = send_partial_http "#{header}#{data.bytesize.to_s(16)}\r\n#{data}"
    socket << "XX0\r\n\r\n"
    response = socket.read_response

    assert_match %r{\AHTTP/1\.1 400 }, response,
      "large chunk split before its terminator: chunk data must be followed by CRLF"
  end

  def test_chunked_request_rejects_invalid_chunk_data_terminator_when_read_ends_inside_terminator
    server_run { |env|
      env['rack.input'].read
      [200, {}, [""]]
    }

    header = "PUT /path HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n"

    cases = [
      ["5\r\nhelloX", nil],
      ["5\r\nhello\r", "Y0\r\n\r\n"],
    ]

    cases.each do |part1, part2|
      socket = send_partial_http "#{header}#{part1}"
      socket << part2 if part2
      response = socket.read_response

      assert_match %r{\AHTTP/1\.1 400 }, response,
        "#{part1.inspect} + #{part2.inspect}: chunk data must be followed by CRLF"
    end
  end

  def test_open_connection_wait(**options)
    server_run(**options) { [200, {}, ["Hello"]] }
    socket = new_socket
    wait_until("server to start waiting for data", timeout: 5) { @tracked_clients.first&.timeout_at }
    socket << GET_10
    assert_equal 'Hello', socket.read_body
  end

  def test_open_connection_wait_no_queue
    test_open_connection_wait(queue_requests: false)
  end

  # Rack may pass a newline in a header expecting us to split it.
  def test_newline_splits
    server_run { [200, {'X-header' => "first line\nsecond line"}, ["Hello"]] }

    response = send_http_read_response "HEAD / HTTP/1.0\r\n\r\n"

    assert_match "x-header: first line\r\nx-header: second line\r\n", response
  end

  def test_newline_splits_in_early_hint
    server_run(early_hints: true) do |env|
      env['rack.early_hints'].call({'X-header' => "first line\nsecond line"})
      [200, {}, ["Hello world!"]]
    end

    response = send_http_read_all "HEAD / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"

    assert_match "x-header: first line\r\nx-header: second line\r\n", response
  end

  # To comply with the Rack spec, we have to split header field values
  # containing newlines into multiple headers.
  def assert_does_not_allow_http_injection(app, opts = {})
    server_run(early_hints: opts[:early_hints], &app)

    response = send_http_read_response "HEAD / HTTP/1.0\r\n\r\n"

    refute_includes response.headers, 'Cookie: hack'
  end

  # HTTP Injection Tests
  #
  # Puma should prevent injection of CR and LF characters into headers, either as
  # CRLF or CR or LF, because browsers may interpret it at as a line end and
  # allow untrusted input in the header to split the header or start the
  #  response body. While it's not documented anywhere and they shouldn't be doing
  # it, Chrome and curl recognize a lone CR as a line end. According to RFC,
  # clients SHOULD interpret LF as a line end for robustness, and CRLF is the
  # specced line end.
  #
  # There are three different tests because there are three ways to set header
  # content in Puma. Regular (rack env), early hints, and a special case for
  # overriding content-length.

  {"cr" => "\r", "lf" => "\n", "crlf" => "\r\n"}.each do |suffix, line_ending|
    # The cr-only case for the following test was CVE-2020-5247
    define_method(:"test_prevent_response_splitting_headers_#{suffix}") do
      app = ->(_) { [200, {'X-header' => "untrusted input#{line_ending}Cookie: hack"}, ["Hello"]] }
      assert_does_not_allow_http_injection(app)
    end

    define_method(:"test_prevent_response_splitting_headers_early_hint_#{suffix}") do
      app = ->(env) do
        env['rack.early_hints'].call("X-header" => "untrusted input#{line_ending}Cookie: hack")
        [200, {}, ["Hello"]]
      end
      assert_does_not_allow_http_injection(app, early_hints: true)
    end

    define_method(:"test_prevent_content_length_injection_#{suffix}") do
      app = ->(_) { [200, {'content-length' => "untrusted input#{line_ending}Cookie: hack"}, ["Hello"]] }
      assert_does_not_allow_http_injection(app)
    end
  end

  # Shutdown should allow pending requests and app-responses to complete.
  def test_shutdown_requests
    opts = {s1_response: /204/, s2_response: /204/}
    shutdown_requests(**opts)
    shutdown_requests(**opts, queue_requests: false)
  end

  def test_shutdown_body_timeout_allows_body_to_complete_during_shutdown
    app_called = false
    server_run(shutdown_body_timeout: 2) do
      app_called = true
      [204, {}, []]
    end

    socket = send_partial_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nh"
    @server.stop
    wait_until("server shutdown") { @server.shutting_down? }
    socket << "ello"

    assert_equal "HTTP/1.1 204 No Content", socket.read_response(timeout: 2).status
    assert @server.thread.join(2), "server did not stop after request body completed"
    assert app_called
  ensure
    begin
      socket&.close
    rescue IOError, SystemCallError
    end
  end

  def test_shutdown_body_timeout_limits_trickled_body
    app_called = false
    server_run(first_data_timeout: 10, shutdown_body_timeout: 0.25) do
      app_called = true
      [204, {}, []]
    end

    expect_continue = "Expect: 100-continue\r\n"
    await_continue = ->(client) do
      response = "HTTP/1.1 100 Continue\r\n\r\n"
      assert_equal response, Timeout.timeout(2) { client.read(response.bytesize) }
    end

    socket = send_http "POST / HTTP/1.1\r\nHost: test.com\r\n#{expect_continue}Content-Type: text/plain\r\nContent-Length: 100000\r\n\r\na"
    chunked = send_http "POST / HTTP/1.1\r\nHost: test.com\r\n#{expect_continue}Transfer-Encoding: chunked\r\n\r\n1\r\na\r\n"
    [socket, chunked].each(&await_continue)

    trickle = -> do
      socket << "a"
      chunked << "1\r\na\r\n"
    end
    trickle.call
    trickler = Thread.new do
      loop do
        sleep 0.05
        trickle.call
      end
    rescue IOError, SystemCallError
    end

    @server.stop
    assert @server.thread.join(2), "server did not stop after shutdown_body_timeout elapsed"
    refute app_called

    trickler.kill.join
    socket.close
    chunked.close
    server_run(first_data_timeout: 10, shutdown_body_timeout: 0.25, queue_requests: false) do
      app_called = true
      [204, {}, []]
    end

    silent = send_http "POST / HTTP/1.1\r\nHost: test.com\r\n#{expect_continue}Content-Length: 100000\r\n\r\na"
    await_continue.call(silent)

    monotonic_time = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    checked_idle_deadline = false
    granted_idle_grace = false
    @server.define_singleton_method(:new_client) do |io, listener|
      client = super(io, listener)
      client.define_singleton_method(:check_deadline) do |&deadline|
        if !checked_idle_deadline && deadline.call && !io.wait_readable(0)
          checked_idle_deadline = true
          super(&monotonic_time)
          granted_idle_grace = true
        else
          super(&deadline)
        end
      end
      client
    end

    idle = send_http "POST / HTTP/1.1\r\nHost: test.com\r\n#{expect_continue}Content-Length: 5\r\n\r\nh"
    await_continue.call(idle)

    stop_started_at = monotonic_time.call
    @server.stop
    expected_deadline = (stop_started_at + 0.25)..(monotonic_time.call + 0.25)
    assert @server.thread.join(2), "server did not stop after shutdown_body_timeout elapsed"
    assert_equal "HTTP/1.1 408 Request Timeout", silent.read_response(timeout: 2).status
    assert_equal "HTTP/1.1 408 Request Timeout", idle.read_response(timeout: 2).status
    refute app_called
    assert_includes expected_deadline, @server.shutdown_body_limit
    assert checked_idle_deadline, "the incomplete body did not reach the idle deadline check"
    refute granted_idle_grace, "an unreadable body was allowed to continue past the deadline"
  ensure
    trickler&.kill
    [socket, chunked, silent, idle].compact.each do |client|
      client.close unless client.closed?
    rescue IOError, SystemCallError
    end
  end

  def test_shutdown_body_timeout_limits_continuously_streamed_chunked_body
    app_called = false
    server_run(first_data_timeout: 10, shutdown_body_timeout: 0.25) do
      app_called = true
      [204, {}, []]
    end

    header = "POST / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n\r\n"
    chunked = send_http header
    chunk = "#{(64 * 1024).to_s(16)}\r\n#{'a' * 64 * 1024}\r\n"
    streamer = Thread.new do
      loop { chunked.write chunk }
    rescue IOError, SystemCallError
    end

    wait_for_bytes_read(header.bytesize + 1)
    @server.stop

    assert @server.thread.join(3), "server did not stop while a chunked body was streamed continuously"
    refute app_called
  ensure
    streamer&.kill
    begin
      chunked&.close
    rescue IOError, SystemCallError
    end
  end

  def test_shutdown_body_timeout_serves_complete_requests_queued_past_deadline
    first_started = Queue.new
    server_run(max_threads: 1, shutdown_body_timeout: 0.25) do |env|
      if env["PATH_INFO"] == "/slow"
        first_started << true
        sleep 1
      end
      [204, {}, []]
    end

    slow = send_http "GET /slow HTTP/1.1\r\nHost: test.com\r\n\r\n"
    first_started.pop
    queued = send_http "GET /queued HTTP/1.1\r\nHost: test.com\r\n\r\n"
    wait_until("second request to queue") { @pool.backlog == 1 }

    @server.stop

    assert_equal "HTTP/1.1 204 No Content", slow.read_response(timeout: 3).status
    assert_equal "HTTP/1.1 204 No Content", queued.read_response(timeout: 3).status
    assert @server.thread.join(3), "server did not stop"
  ensure
    begin
      slow&.close
      queued&.close
    rescue IOError, SystemCallError
    end
  end

  def test_shutdown_body_timeout_applies_when_unbuffered_pool_is_full
    server_run(queue_requests: false, max_threads: 1, first_data_timeout: 10, shutdown_body_timeout: 0.25) do
      [204, {}, []]
    end

    slow = send_partial_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length: 100000\r\n\r\na"
    trickler = Thread.new do
      loop { sleep 0.05; slow << "a" }
    rescue IOError, SystemCallError
    end
    blocked = Queue.new
    @pool.define_singleton_method(:wait_until_not_full) do
      blocked << true
      super()
    end
    waiting = send_http "GET / HTTP/1.1\r\nHost: test.com\r\n\r\n"
    Timeout.timeout(5) { blocked.pop }

    @server.stop

    assert @server.thread.join(3), "server did not stop while its only thread read a trickled body"
  ensure
    trickler&.kill
    begin
      slow&.close
      waiting&.close
    rescue IOError, SystemCallError
    end
  end

  def test_shutdown_body_timeout_rejects_upload_queued_past_grace
    first_started = Queue.new
    app_paths = []
    server_run(max_threads: 1, shutdown_body_timeout: 0.25) do |env|
      app_paths << env["PATH_INFO"]
      if env["PATH_INFO"] == "/slow"
        first_started << true
        sleep 2
      end
      [204, {}, []]
    end

    slow = send_http "GET /slow HTTP/1.1\r\nHost: test.com\r\n\r\n"
    first_started.pop
    queued = send_http "POST /queued HTTP/1.1\r\nHost: test.com\r\nContent-Length: 100000\r\n\r\na"
    wait_until("second request to queue") { @pool.backlog == 1 }

    @server.stop

    assert_equal "HTTP/1.1 204 No Content", slow.read_response(timeout: 4).status
    assert_equal "HTTP/1.1 408 Request Timeout", queued.read_response(timeout: 4).status
    assert_equal ["/slow"], app_paths
    assert @server.thread.join(3), "server did not stop"
  ensure
    begin
      slow&.close
      queued&.close
    rescue IOError, SystemCallError
    end
  end

  def test_shutdown_body_timeout_restarts_with_server
    server_run(shutdown_body_timeout: 0.5) { [204, {}, []] }
    @server.begin_restart(true)
    sleep 0.6
    @server.run

    socket = send_partial_http "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length: 5\r\n\r\nh"
    @server.stop
    wait_until("server shutdown") { @server.shutting_down? }
    socket << "ello"

    assert_equal "HTTP/1.1 204 No Content", socket.read_response(timeout: 2).status
    assert @server.thread.join(3), "server did not stop"
  ensure
    begin
      socket&.close
    rescue IOError, SystemCallError
    end
  end

  def send_buffered_request(request)
    @server.define_singleton_method(:new_client) do |io, listener|
      io.ungetbyte(io.read(request.bytesize))
      super(io, listener)
    end

    send_http request
  end

  def test_zero_first_data_timeout_reads_complete_body_without_queue
    body = "a" * 256 * 1024
    request = "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
    body_sizes = []
    server_run(queue_requests: false, first_data_timeout: 0) do |env|
      body_sizes << env["rack.input"].read.bytesize
      [204, {}, []]
    end

    socket = send_buffered_request(request)

    assert_equal "HTTP/1.1 204 No Content", socket.read_response(timeout: 3).status
    assert_equal [body.bytesize], body_sizes
  ensure
    begin
      socket&.close
    rescue IOError, SystemCallError
    end
  end

  def test_zero_first_data_timeout_still_applies_shutdown_body_timeout
    server_run(queue_requests: false, first_data_timeout: 0, shutdown_body_timeout: 0.25) { [204, {}, []] }

    header = "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length: #{1024 * 1024 * 1024}\r\n\r\n"
    chunk = "a" * 64 * 1024
    socket = send_buffered_request(header + chunk)
    streamer = Thread.new do
      loop { socket.write chunk }
    rescue IOError, SystemCallError
    end
    wait_for_bytes_read(header.bytesize + 1)
    @server.stop

    assert @server.thread.join(3), "server did not stop while a body was streamed with first_data_timeout 0"
  ensure
    streamer&.kill
    begin
      socket&.close
    rescue IOError, SystemCallError
    end
  end

  def test_shutdown_body_timeout_counts_chunk_framing
    server_run(queue_requests: false, first_data_timeout: 10, shutdown_body_timeout: 0.25) { [204, {}, []] }

    header = "POST / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n\r\n"
    chunked = send_http header
    chunk = "#{'0' * 4060}1\r\na\r\n" * 16
    streamer = Thread.new do
      loop { chunked.write chunk }
    rescue IOError, SystemCallError
    end

    wait_for_bytes_read(header.bytesize + 1)
    @server.stop

    assert @server.thread.join(3), "server did not stop while padded chunks were streamed"
  ensure
    streamer&.kill
    begin
      chunked&.close
    rescue IOError, SystemCallError
    end
  end

  # Requests still pending after `force_shutdown_after` should have connection closed (408 w/pending POST body).
  # App-responses still pending should return 503 (uncaught Puma::ThreadPool::ForceShutdown exception).
  def test_force_shutdown
    opts = {s1_complete: false, s1_response: /503/, s2_response: nil, force_shutdown_after: 0}
    shutdown_requests(**opts)
    shutdown_requests(**opts, queue_requests: false)
    shutdown_requests(**opts, post: true, s2_response: /408/)
  end

  def test_http11_connection_header_queue
    server_run { [200, {}, [""]] }

    socket = send_http GET_11
    response = socket.read_response

    assert_equal "HTTP/1.1 200 OK", response.status
    assert_equal ["content-length: 0"], response.headers

    socket << "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"
    response = socket.read_response

    assert_equal "HTTP/1.1 200 OK", response.status
    assert_equal ["connection: close", "content-length: 0"], response.headers

    socket = send_http "GET / HTTP/1.1\r\nHost: test.com\r\n\r\n"
    response = socket.read_response
    assert_equal "HTTP/1.1 200 OK", response.status
    assert_equal ["content-length: 0"], response.headers

    socket << "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"
    response = socket.read_response
    assert_equal "HTTP/1.1 200 OK", response.status
    assert_equal ["connection: close", "content-length: 0"], response.headers
  end

  def test_http10_connection_header_queue
    server_run { [200, {}, [""]] }

    socket = send_http "GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n"
    response = socket.read_response

    assert_equal "HTTP/1.0 200 OK", response.status
    assert_equal ["connection: keep-alive", "content-length: 0"], response.headers

    socket << "GET / HTTP/1.0\r\n\r\n"
    response = socket.read_response
    assert_equal "HTTP/1.0 200 OK", response.status
    assert_equal ["content-length: 0"], response.headers
  end

  def test_http11_connection_header_no_queue
    server_run(queue_requests: false) { [200, {}, [""]] }
    response = send_http_read_response GET_11
    assert_equal "HTTP/1.1 200 OK", response.status
    assert_equal ["connection: close", "content-length: 0"], response.headers
  end

  def test_http10_connection_header_no_queue
    server_run(queue_requests: false) { [200, {}, [""]] }
    response = send_http_read_response GET_10
    assert_equal "HTTP/1.0 200 OK", response.status
    assert_equal ["content-length: 0"], response.headers
  end

  def stub_accept_nonblock(error)
    @bind_port = (@server.add_tcp_listener HOST, 0).addr[1]
    io = @server.binder.ios.last

    accept_old = io.method(:accept_nonblock)
    io.singleton_class.send :define_method, :accept_nonblock do
      accept_old.call.close
      raise error
    end

    @server.run
    new_socket.read
    @server.stop(true)
  end

  # System-resource errors such as EMFILE should not be silently swallowed by accept loop.
  def test_accept_emfile
    stub_accept_nonblock Errno::EMFILE.new('accept(2)')
    refute_empty @log_writer.stderr.string, "Expected EMFILE error not logged"
  end

  def test_accept_emfile_is_not_retried_in_a_tight_loop
    @bind_port = (@server.add_tcp_listener HOST, 0).addr[1]
    io = @server.binder.ios.last
    attempts = 0
    io.singleton_class.send(:define_method, :accept_nonblock) { |*| attempts += 1; raise Errno::EMFILE, 'accept(2)' }
    @server.run
    new_socket
    sleep 0.5

    assert_operator attempts, :<=, 10
    assert_operator @log_writer.stderr.string.scan("EMFILE").size, :<=, 2
  end

  def test_accept_loop_survives_a_failing_log_write
    @log_writer.define_singleton_method(:unknown_error) { |*| raise Errno::ENOSPC }
    @log_writer.define_singleton_method(:log) { |*| raise Errno::ENOSPC }
    @server = Puma::Server.new @app, @events, log_writer: @log_writer, min_threads: 1
    @bind_port = (@server.add_tcp_listener HOST, 0).addr[1]
    io = @server.binder.ios.last
    accept_old = io.method(:accept_nonblock)
    errors = [Errno::EMFILE.new('accept(2)'), StandardError.new('accept(2)')]
    io.singleton_class.send :define_method, :accept_nonblock do
      if (error = errors.shift)
        accept_old.call.close
        raise error
      end
      accept_old.call
    end
    thread = @server.run

    new_socket
    new_socket

    assert_equal "HTTP/1.1 200 OK", send_http_read_response(GET_11, timeout: 5).status
    assert thread.alive?, "accept loop died after a log write failed"
  end

  def test_shutdown_survives_a_failing_log_write
    @log_writer.define_singleton_method(:debug) { |*| raise Errno::ENOSPC }
    @log_writer.define_singleton_method(:unknown_error) { |*| raise Errno::ENOSPC }
    server_run drain_on_shutdown: true

    assert_equal "HTTP/1.1 200 OK", send_http_read_response(GET_11).status

    @server.stop
    assert @server.thread.join(5), "server thread did not stop"
    assert @server.instance_variable_get(:@thread_pool).instance_variable_get(:@shutdown),
      "graceful shutdown did not run"
  end

  def test_server_thread_survives_a_failing_log_write_after_a_shutdown_error
    @log_writer.define_singleton_method(:unknown_error) { |*| raise Errno::ENOSPC }
    @events.define_singleton_method(:fire) { |_, state = nil| raise "state hook failed" if state == :stop }
    server_run

    @server.stop
    thread = @server.thread
    assert thread.join(5), "server thread did not stop"
    thread.value
  ensure
    @server.instance_variable_get(:@reactor)&.shutdown
    @pool&.shutdown 1
  end

  # Retryable errors such as ECONNABORTED should be silently swallowed by accept loop.
  def test_accept_econnaborted
    # Match Ruby #accept_nonblock implementation, ECONNABORTED error is extended by IO::WaitReadable.
    error = Errno::ECONNABORTED.new('accept(2) would block').tap {|e| e.extend IO::WaitReadable}
    stub_accept_nonblock(error)
    assert_empty @log_writer.stderr.string
  end

  # see      https://github.com/puma/puma/issues/2390
  # fixed by https://github.com/puma/puma/pull/2279
  #
  def test_client_quick_close_no_lowlevel_error_handler_call
    handler = ->(err, env, status) {
      @log_writer.stdout.write "LLEH #{err.message}"
      [500, {"Content-Type" => "application/json"}, ["{}\n"]]
    }

    server_run(lowlevel_error_handler: handler) { [200, {}, ['Hello World']] }

    socket = send_http GET_11
    assert_match 'Hello World', socket.read_body
    socket.close
    send_http(GET_10).close
    send_http("GET / HTTP").close

    wait_until("all three clients to close", timeout: 5) do
      @tracked_clients.size == 3 && @tracked_clients.all?(&:closed?)
    end
    assert_empty @log_writer.stdout.string
  end

  def test_idle_connections_closed_immediately_on_shutdown
    server_run
    socket = new_socket
    reactor = @server.instance_variable_get(:@reactor)
    wait_until("idle connection to enter the reactor", timeout: 5) { reactor.reactor_size == 1 }
    @server.stop false

    assert socket.wait_readable(1), 'Unexpected timeout'
    assert_raises EOFError do
      socket.read_nonblock(256)
    end
  end

  def test_shutdown_with_buffered_keep_alive_request
    assert_keep_alive_request_closed_during_shutdown(:stop, true)
  end

  def test_shutdown_with_late_keep_alive_request
    assert_keep_alive_request_closed_during_shutdown(:stop, false)
  end

  def test_restart_with_buffered_keep_alive_request
    assert_keep_alive_request_closed_during_shutdown(:begin_restart, true)
  end

  def test_restart_with_late_keep_alive_request
    assert_keep_alive_request_closed_during_shutdown(:begin_restart, false)
  end

  def assert_keep_alive_request_closed_during_shutdown(command, buffered)
    response_ready = Queue.new
    resume = Queue.new
    server_run(max_threads: 1) { [200, {}, ["hello"]] }
    @server.define_singleton_method(:handle_request) do |*args|
      result = super(*args)
      response_ready << result
      resume.pop
      result
    end

    socket = new_socket
    socket.write(buffered ? GET_11 + GET_11 : GET_11)
    assert_equal :keep_alive, Timeout.timeout(5) { response_ready.pop }
    socket.write(GET_11) unless buffered

    @server.public_send(command)
    wait_until("pool shutdown", timeout: 5) do
      @pool.with_mutex { @pool.instance_variable_get(:@shutdown) }
    end
    resume.close

    response = Timeout.timeout(5) { socket.read }
    assert @server.instance_variable_get(:@thread).join(5), "Server did not stop"
    assert_equal ["200"], response.scan(/HTTP\/1\.1 (\d{3})/).flatten
    assert_includes response, "\r\n\r\nhello"
    assert_equal 1, @server.requests_count
    assert_empty @log_writer.stderr.string
  ensure
    resume&.close
    socket&.close
    # Restart retains listeners for a successor; this test has none.
    @server.binder.close_listeners if command == :begin_restart
  end

  def test_run_stop_thread_safety
    100.times do
      thread = @server.run
      @server.stop
      assert thread.join(1)
    end
  end

  def test_command_ignored_before_run
    @server.stop # ignored
    @server.run
    @server.halt(true)
    assert_equal :halt, @server.instance_variable_get(:@status)
  end

  def test_custom_io_selector
    backend = NIO::Selector.backends.first

    @server = Puma::Server.new @app, @events, {log_writer: @log_writer, :io_selector_backend => backend, date_header: false}
    @server.run

    selector = @server.instance_variable_get(:@reactor).instance_variable_get(:@selector)

    assert_equal selector.backend, backend
  end

  def test_drain_on_shutdown(drain=true)
    num_connections = 10

    wait = Queue.new
    server_run(drain_on_shutdown: drain, max_threads: 1) do
      wait.pop
      [200, {}, ["DONE"]]
    end
    connections = Array.new(num_connections) { send_http GET_10 }
    @server.stop
    wait.close
    bad = 0
    connections.each do |s|
      begin
        if s.wait_readable(1) and drain # JRuby may hang on read with drain is false
          assert_match 'DONE', s.read_body
        else
          bad += 1
        end
      rescue Errno::ECONNRESET
        bad += 1
      end
    end
    if drain
      assert_equal 0, bad
    else
      refute_equal 0, bad
    end
  end

  def test_not_drain_on_shutdown
    test_drain_on_shutdown false
  end

  def test_no_accept_after_stop_while_waiting_for_thread
    started_connections = Queue.new
    wait = Queue.new

    server_run(queue_requests: false, max_threads: 1, drain_on_shutdown: false) do
      started_connections << true
      wait.pop
      [200, {}, ["DONE"]]
    end

    busy = send_http GET_10
    started_connections.pop

    waiting_for_thread = Queue.new
    @pool.define_singleton_method(:wait_until_not_full) do
      waiting_for_thread << true
      super()
    end

    pending = send_http GET_10
    waiting_for_thread.pop

    @server.stop
    wait.close
    assert_match 'DONE', busy.read_body

    served = begin
      pending.wait_readable(1) && pending.read_body.include?('DONE')
    rescue Errno::ECONNRESET, EOFError
      false
    end

    refute served, 'Connection accepted after stop command was served'
  end

  def test_accepts_while_io_bound_request_runs_without_queue_requests
    wait = Queue.new

    server_run(queue_requests: false, max_threads: 1, max_io_threads: 1) do |env|
      if env['PATH_INFO'] == '/io'
        env['puma.mark_as_io_bound'].call
        wait.pop
      end
      [200, {}, ["DONE"]]
    end

    send_http "GET /io HTTP/1.0\r\n\r\n"

    assert_match 'DONE', send_http(GET_10).read_body(timeout: 2)
  ensure
    wait.close
  end

  def test_form_data_encoding_windows_bom
    req_body = nil

    str = "──── Hello,World,From,Puma ────\r\n"

    file_contents = str * 5_500 # req body is > 256 kB

    file_bytesize = file_contents.bytesize + 3 # 3 = BOM byte size

    fio = Tempfile.create 'win_bom_utf8_'

    temp_file_path = fio.path
    fio.close

    File.open temp_file_path, "wb:UTF-8" do |f|
      f.write "\xEF\xBB\xBF#{file_contents}"
    end

    server_run do |env|
      req_body = env['rack.input'].read
      [200, {}, [req_body]]
    end

    cmd = "curl -H 'transfer-encoding: chunked' --form data=@#{temp_file_path} http://127.0.0.1:#{@bind_port}/"

    out_r, _, _ = spawn_cmd cmd

    out_r.wait_readable 3

    form_file_data = req_body.split("\r\n\r\n", 2)[1].sub(/\r\n----\S+\r\n\z/, '')

    assert_equal file_bytesize, form_file_data.bytesize
    assert_equal out_r.read.bytesize, req_body.bytesize
  ensure
    File.unlink(temp_file_path) if File.exist? temp_file_path
  end

  def test_form_data_encoding_windows
    req_body = nil

    str = "──── Hello,World,From,Puma ────\r\n"

    file_contents = str * 5_500 # req body is > 256 kB

    file_bytesize = file_contents.bytesize

    fio = tempfile_create 'win_utf8_', file_contents

    temp_file_path = fio.path
    fio.close

    server_run do |env|
      req_body = env['rack.input'].read
      [200, {}, [req_body]]
    end

    cmd = "curl -H 'transfer-encoding: chunked' --form data=@#{temp_file_path} http://127.0.0.1:#{@bind_port}/"

    out_r, _, _ = spawn_cmd cmd

    out_r.wait_readable 3

    form_file_data = req_body.split("\r\n\r\n", 2)[1].sub(/\r\n----\S+\r\n\z/, '')

    assert_equal file_bytesize, form_file_data.bytesize
    assert_equal out_r.read.bytesize, req_body.bytesize
  end

  def spawn_cmd(env = {}, cmd)
    opts = {}

    out_r, out_w = IO.pipe
    opts[:out] = out_w

    err_r, err_w = IO.pipe
    opts[:err] = err_w

    out_r.binmode
    err_r.binmode

    pid = spawn(env, cmd, opts)
    [out_w, err_w].each(&:close)
    [out_r, err_r, pid]
  end

  def test_crlf_trailer_smuggle
    server_run do |env|
      [200, {}, [""]]
    end

    smuggled_payload = <<~REQ.gsub("\n", "\r\n")
      GET / HTTP/1.1
      Transfer-Encoding: chunked
      Host: whatever

      0
      X:POST / HTTP/1.1
      Host: whatever

      GET / HTTP/1.1
      Host: whatever

    REQ

    response = send_http_read_all smuggled_payload
    assert_equal 2, response.scan("HTTP/1.1 200 OK").size
  end

  def test_chunked_request_trailer_exceeds_max_header_size
    app_called = false
    server_run(environment: :production) { |env|
      app_called = true
      [200, {}, [""]]
    }

    # a trailer section that never terminates must be rejected once it exceeds
    # the limit, not buffered until the client stops sending
    trailer = "X-Trailer: #{'x' * (Puma::Client::MAX_CHUNK_HEADER_SIZE + 2)}"
    header = "GET / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n\r\n"
    response = send_http_read_response "#{header}1\r\nh\r\n0\r\n#{trailer}", timeout: 3

    assert_equal "HTTP/1.1 400 Bad Request\r\nconnection: close\r\ncontent-length: 0\r\n\r\n", response
    refute app_called
  end

  def test_chunked_request_trailer_exceeds_max_header_size_split
    app_called = false
    server_run(environment: :production) { |env|
      app_called = true
      [200, {}, [""]]
    }

    header = "GET / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nh\r\n0\r\nX-Trailer: "

    # the last write takes the buffered trailer past the limit
    junk = "x" * (Puma::Client::MAX_CHUNK_HEADER_SIZE / 4)
    socket = send_partial_http(header, junk, junk, junk)
    socket << junk

    assert_equal "HTTP/1.1 400 Bad Request\r\nconnection: close\r\ncontent-length: 0\r\n\r\n", socket.read_response(timeout: 3)
    refute app_called
  end

  def test_chunked_request_terminated_trailer_exceeds_max_header_size
    app_called = false
    server_run(environment: :production) { |env|
      app_called = true
      [200, {}, [""]]
    }

    # one byte over the limit, terminator included, sent in a single write
    trailer = "X-Trailer: #{'x' * (Puma::Client::MAX_CHUNK_HEADER_SIZE - 14)}\r\n\r\n"
    assert_equal Puma::Client::MAX_CHUNK_HEADER_SIZE + 1, trailer.bytesize
    header = "GET / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n\r\n"
    response = send_http_read_response "#{header}1\r\nh\r\n0\r\n#{trailer}"

    assert_equal "HTTP/1.1 400 Bad Request\r\nconnection: close\r\ncontent-length: 0\r\n\r\n", response
    refute app_called
  end

  def test_chunked_request_trailer_at_max_header_size_split
    body = nil
    server_run { |env|
      body = env['rack.input'].read
      [200, {}, [""]]
    }

    trailer = "X-Trailer: #{'x' * (Puma::Client::MAX_CHUNK_HEADER_SIZE - 15)}\r\n\r\n"
    assert_equal Puma::Client::MAX_CHUNK_HEADER_SIZE, trailer.bytesize
    socket = send_partial_http "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nh\r\n0\r\n#{trailer[0..-5]}"
    socket << trailer[-4..]

    assert_equal "HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-length: 0\r\n\r\n", socket.read_response
    assert_equal "h", body
  end

  queue_request_options = [true, false]
  {'content_length' => 'Content_Length: 0', 'transfer_encoding' => 'Transfer_Encoding: chunked'}.each do |name, header|
    queue_request_options.each do |queue_requests|
      define_method("test_underscore_framing_#{name}_queue_requests_#{queue_requests}") do
        requests = Queue.new
        server_run(queue_requests: queue_requests) do |env|
          requests << env['PATH_INFO']
          [200, {}, ['OK']]
        end

        socket = send_http "POST /invalid HTTP/1.1\r\nHost: test.com\r\n#{header}\r\n\r\n#{GET_11}"
        response = socket.read_all

        assert_equal ['400'], response.scan(/HTTP\/1\.1 (\d{3})/).flatten
        assert_predicate requests, :empty?
        assert_raises(EOFError) { socket.read_response }
      end
    end

    define_method("test_underscore_framing_#{name}_pipelined") do
      requests = Queue.new
      server_run do |env|
        requests << env['PATH_INFO']
        [200, {}, ['OK']]
      end

      socket = send_http "#{GET_11}POST /invalid HTTP/1.1\r\nHost: test.com\r\n#{header}\r\n\r\n#{GET_11}"
      response = socket.read_all

      assert_equal ['200', '400'], response.scan(/HTTP\/1\.1 (\d{3})/).flatten
      assert_equal '/', requests.pop(true)
      assert_predicate requests, :empty?
      assert_raises(EOFError) { socket.read_response }
    end

    define_method("test_underscore_framing_#{name}_keep_alive_fragmented") do
      requests = Queue.new
      server_run do |env|
        requests << env['PATH_INFO']
        [200, {}, ['OK']]
      end

      socket = send_http GET_11
      assert_equal 'HTTP/1.1 200 OK', socket.read_response.status
      socket << "POST /invalid HTTP/1.1\r\nHost: test.com\r\n#{header}\r\n"
      socket << "Expect: 100-continue\r\n\r\n"
      response = socket.read_all

      assert_equal ['400'], response.scan(/HTTP\/1\.1 (\d{3})/).flatten
      assert_equal '/', requests.pop(true)
      assert_predicate requests, :empty?
      assert_raises(EOFError) { socket.read_response }
    end
  end

  def test_auto_trim_with_variable_pool_size
    server_run(min_threads: 1, max_threads: 2, auto_trim_time: 1)
    assert @pool.instance_variable_get(:@auto_trim)
  end

  def test_auto_trim_with_fixed_pool_size
    server_run(min_threads: 2, max_threads: 2, auto_trim_time: 1)
    refute @pool.instance_variable_get(:@auto_trim)
  end

  def test_stats_ok_before_run
    assert_equal({max_threads: @server.max_threads, requests_count: 0}, @server.stats)
  end

  def test_update_thread_pool_min_max
    started = Queue.new
    release = Queue.new
    server_run(min_threads: 1, max_threads: 1, auto_trim_time: 1) do |env|
      started << true
      release.pop
      [200, {}, [env['rack.url_scheme']]]
    end

    assert_equal 1, @server.stats[:running]

    @server.update_thread_pool_min_max(min: 3, max: 3)

    requests = send_http_array 5
    Timeout.timeout(5) { 3.times { started.pop } }
    release.close
    requests.each(&:read_response)

    assert_equal 3, @pool.max
    assert_equal 3, @pool.min
    assert_equal 3, @server.max_threads
    assert_equal 3, @server.min_threads
    assert_equal 3, @pool.spawned
  ensure
    release.close
  end

  def test_plugin_control_update_thread_pool_min_max_preserves_defaults
    server_run(min_threads: 1, max_threads: 5)
    control = Puma::ServerPluginControl.new(@server)

    control.update_thread_pool_min_max(min: 2, max: 8)
    control.update_thread_pool_min_max

    assert_empty @log_writer.stdout.string
    assert_equal 2, @server.min_threads
    assert_equal 2, @pool.min
    assert_equal 8, @server.max_threads
    assert_equal 8, @pool.max
  end

  def test_update_thread_pool_min_max_warns_if_min_greater_than_max
    server_run(min_threads: 1, max_threads: 1, auto_trim_time: 1)

    @server.update_thread_pool_min_max(min: 5, max: 1)

    assert_equal "`min' value cannot be greater than `max' value.\n", @log_writer.stdout.string
    assert_equal 1, @pool.max
    assert_equal 1, @pool.min
    assert_equal 1, @server.max_threads
    assert_equal 1, @server.min_threads
    assert_equal 1, @pool&.spawned
  end

  def test_update_thread_pool_min_max_warns_if_min_less_than_zero
    server_run(min_threads: 1, max_threads: 1, auto_trim_time: 1)

    @server.update_thread_pool_min_max(min: -1, max: 5)

    assert_equal "`min' value cannot be less than 0\n", @log_writer.stdout.string
    assert_equal 1, @pool.max
    assert_equal 1, @pool.min
    assert_equal 1, @server.max_threads
    assert_equal 1, @server.min_threads
    assert_equal 1, @pool&.spawned
  end

  def test_update_thread_pool_min_max_allows_min_zero
    server_run(min_threads: 1, max_threads: 5, auto_trim_time: 1)

    @server.update_thread_pool_min_max(min: 0, max: 5)

    assert_empty @log_writer.stdout.string
    assert_equal 5, @pool.max
    assert_equal 0, @pool.min
    assert_equal 5, @server.max_threads
    assert_equal 0, @server.min_threads
  end

  def test_update_thread_pool_min_max_shrinks_busy_pool
    started = Queue.new
    release = Queue.new
    exited = Queue.new

    @app = ->(_env) do
      started << true
      release.pop
      [200, {}, ["ok"]]
    end

    server_run(
      min_threads: 1,
      max_threads: 4,
      auto_trim_time: 1,
      before_thread_exit: [{ id: nil, block: proc { exited << true }, cluster_only: false }]
    )

    req_ary = send_http_array 6
    4.times { started.pop }
    wait_until(timeout: 2) { @pool.backlog == 2 }

    assert_equal 4, @pool.spawned
    assert_equal 2, @pool.backlog

    @server.update_thread_pool_min_max(max: 2)

    2.times { release << true }
    wait_until(timeout: 2) { @pool.spawned == 2 }

    assert_equal 2, @pool.spawned
    assert_equal 2, @pool.backlog
    assert_equal 2, exited.size

    4.times { release << true }
    responses = req_ary.map(&:read_response)

    assert_equal 6, responses.size
    assert responses.all? { |r| r.status == "HTTP/1.1 200 OK" }
    assert_equal 2, @pool.spawned
    assert_equal 0, @pool.backlog
  ensure
    6.times { release << true }
  end

  def test_update_thread_pool_min_max_shrinks_idle_fixed_pool
    server_run(min_threads: 4, max_threads: 4, auto_trim_time: 1)

    refute @pool.instance_variable_get(:@auto_trim)
    assert_equal 4, @pool.spawned

    @server.update_thread_pool_min_max(min: 2, max: 2)
    wait_until(timeout: 2) { @pool.spawned == 2 }

    assert_equal 2, @pool.spawned
    assert_equal 2, @pool.waiting
  end

  def test_response_write_boundaries
    chunked_arr = Class.new(Array) { def to_ary; nil; end }
    small_file = "a" * 1024
    large_file = "z" * (Puma::Response::IO_BODY_MAX + 4096)
    large_single = "x" * Puma::Response::BODY_LEN_MAX
    big_chunk = "y" * ((Puma::Response::IO_BUFFER_LEN_MAX / 2) + 1024)
    cases = {
      "/small_file"   => [[200, {}, tempfile_create("puma_small", small_file)], small_file],
      "/large_file"   => [[200, {}, tempfile_create("puma_large", large_file)], large_file],
      "/large_single" => [[200, {}, [large_single]], large_single],
      "/single_nil"   => [[200, { "content-length" => "0" }, [nil]], ""],
      "/large_multi"  => [[200, {}, [big_chunk, big_chunk, "tail"]], "#{big_chunk}#{big_chunk}tail"],
      "/chunked_arr"  => [[200, {}, chunked_arr.new([big_chunk, big_chunk, "tail"])], "#{big_chunk}#{big_chunk}tail"],
      "/empty_enum"   => [[200, {}, Enumerator.new { |y| y << "" }], "0\r\n\r\n"],
      "/chunked_enum" => [[200, {}, Enumerator.new { |y| y << "chunk1"; y << "chunk2" }], "chunk1chunk2"],
      "/sized_enum"   => [[200, { "content-length" => "10" }, Enumerator.new { |y| y << "part1"; y << "part2" }], "part1part2"]
    }
    server_run { |env| cases.fetch(env["PATH_INFO"]).first }
    socket = new_socket
    cases.each do |path, (_, expected)|
      socket << "GET #{path} HTTP/1.1\r\nHost: test.com\r\n\r\n"
      response = socket.read_response
      assert_equal "HTTP/1.1 200 OK", response.status, path
      actual = response.headers.include?("transfer-encoding: chunked") && response.body != "0\r\n\r\n" ? response.decode_body : response.body
      assert expected == actual, "body mismatch for #{path} (expected #{expected.bytesize}B, got #{actual.bytesize}B)"
    end
  end

  def test_pipelined_keepalive_requeue_does_not_touch_client_after_handoff
    skip_unless :unix
    server_run(min_threads: 1, max_threads: 1) { |_env| [200, { "content-type" => "text/plain" }, ["ok"]] }

    socket_server, socket_client = UNIXSocket.pair
    socket_client.write("GET / HTTP/1.1\r\nHost: test.com\r\n\r\n" * 2)

    client = @server.new_client(socket_server, socket_server)
    processor = Puma::ThreadPool::ProcessorThread.new(@pool)

    handed_off = false
    post_handoff_calls = []
    proxy = Object.new
    proxy.define_singleton_method(:method_missing) do |name, *args, &blk|
      post_handoff_calls << name if handed_off
      client.public_send(name, *args, &blk)
    end
    proxy.define_singleton_method(:respond_to_missing?) { |name, include_private = false| client.respond_to?(name, include_private) }

    @pool.stub(:waiting, 0) do
      @pool.stub(:<<, ->(_c) { handed_off = true }) do
        @server.process_client(processor, proxy)
      end
    end

    assert handed_off, "expected client to be requeued to thread pool"
    assert_empty post_handoff_calls, "client was touched after handoff: #{post_handoff_calls.inspect}"
  ensure
    socket_client&.close
    socket_server&.close
  end

  def test_reactor_handoff_does_not_touch_client_after_handoff
    skip_unless :unix
    server_run(min_threads: 1, max_threads: 1) { |_env| [200, { "content-type" => "text/plain" }, ["ok"]] }

    socket_server, socket_client = UNIXSocket.pair
    socket_client.write("GET / HTTP/1.1\r\nHost: test.com\r\n\r\n")

    client = @server.new_client(socket_server, socket_server)
    processor = Puma::ThreadPool::ProcessorThread.new(@pool)
    reactor = @server.instance_variable_get(:@reactor)

    handed_off = false
    post_handoff_calls = []
    proxy = Object.new
    proxy.define_singleton_method(:method_missing) do |name, *args, &blk|
      post_handoff_calls << name if handed_off
      client.public_send(name, *args, &blk)
    end
    proxy.define_singleton_method(:respond_to_missing?) { |name, include_private = false| client.respond_to?(name, include_private) }

    reactor.stub(:add, ->(_c) { handed_off = true }) do
      @server.process_client(processor, proxy)
    end

    assert handed_off, "expected client to be handed to reactor"
    assert_empty post_handoff_calls, "client was touched after handoff: #{post_handoff_calls.inspect}"
  ensure
    socket_client&.close
    socket_server&.close
  end

  def test_initial_reactor_handoff_does_not_touch_client_after_handoff
    skip_unless :unix
    server_run(min_threads: 1, max_threads: 1) { |_env| [200, { "content-type" => "text/plain" }, ["ok"]] }

    socket_server, socket_client = UNIXSocket.pair
    client = @server.new_client(socket_server, socket_server)
    processor = Puma::ThreadPool::ProcessorThread.new(@pool)
    reactor = @server.instance_variable_get(:@reactor)

    handed_off = false
    post_handoff_calls = []
    proxy = Object.new
    proxy.define_singleton_method(:method_missing) do |name, *args, &blk|
      post_handoff_calls << name if handed_off
      client.public_send(name, *args, &blk)
    end
    proxy.define_singleton_method(:respond_to_missing?) { |name, include_private = false| client.respond_to?(name, include_private) }

    reactor.stub(:add, ->(_c) { handed_off = true }) do
      refute @server.process_client(processor, proxy)
    end

    assert handed_off, "expected client to be handed to reactor"
    assert_empty post_handoff_calls, "client was touched after handoff: #{post_handoff_calls.inspect}"
  ensure
    socket_client&.close
    socket_server&.close
  end

  def test_prepare_response_uses_narrow_client_interface
    skip_unless :unix
    server_run(min_threads: 1, max_threads: 1)
    narrow_client_class = Struct.new(:env, :io, :requests_served, :take_pending_write)
    socket_server, socket_client = UNIXSocket.pair
    client = narrow_client_class.new(
      { "REQUEST_METHOD" => "GET", "SERVER_PROTOCOL" => "HTTP/1.1" },
      socket_server,
      0,
      nil
    ).freeze

    refute_respond_to client, :io_buffer
    result = @server.prepare_response(200, { "content-type" => "text/plain" }, ["hello"], 1, client)
    assert_equal :keep_alive, result

    socket_server.close
    assert_equal "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: 5\r\n\r\nhello", socket_client.read
  ensure
    socket_client&.close
    socket_server&.close unless socket_server&.closed?
  end

  def test_reentrant_prepare_response_does_not_corrupt_buffers
    skip_unless :unix
    server_run(min_threads: 1, max_threads: 1)
    narrow_client_class = Struct.new(:env, :io, :requests_served, :take_pending_write)

    outer_server, outer_client = UNIXSocket.pair
    inner_server, inner_client = UNIXSocket.pair

    env = { "REQUEST_METHOD" => "GET", "SERVER_PROTOCOL" => "HTTP/1.1" }
    c_outer = narrow_client_class.new(env, outer_server, 0, nil).freeze
    c_inner = narrow_client_class.new(env, inner_server, 0, nil).freeze

    reentrant_body = Object.new
    srv = @server
    reentrant_body.define_singleton_method(:each) { |&b| b.call("outer") }
    reentrant_body.define_singleton_method(:to_ary) do
      srv.prepare_response(200, { "content-type" => "text/plain" }, ["inner"], 1, c_inner)
      ["outer"]
    end

    @server.prepare_response(200, { "content-type" => "text/plain" }, reentrant_body, 1, c_outer)

    outer_server.close
    inner_server.close
    assert_equal "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: 5\r\n\r\nouter", outer_client.read
    assert_equal "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: 5\r\n\r\ninner", inner_client.read
  ensure
    outer_client&.close
    outer_server&.close unless outer_server&.closed?
    inner_client&.close
    inner_server&.close unless inner_server&.closed?
  end

  def test_path_backed_response_file_closed_on_write_error
    rack_body = Object.new
    rack_body.define_singleton_method(:each){}
    rack_body.define_singleton_method(:to_path) { __FILE__ }
    reader, writer = IO.pipe
    client = Puma::Client.new(writer, { "REQUEST_METHOD" => "GET", "SERVER_PROTOCOL" => "HTTP/1.0" })

    [{}, { "content-length" => File.size(__FILE__).to_s }].each do |headers|
      response_file = nil
      fail_write = lambda do |_socket, body, *_args|
        response_file = body
        raise Errno::EPIPE
      end

      @server.stub(:fast_write_response, fail_write) do
        assert_raises(Errno::EPIPE) do
          @server.prepare_response(200, headers, rack_body, 1, client)
        end
        assert response_file.closed?, "separately opened response file must be closed"
      end
    ensure
      response_file&.close
    end
  ensure
    reader&.close unless reader&.closed?
    writer&.close unless writer&.closed?
  end

  def test_const_response_headers_are_lowercase
    Puma::Const::ERROR_RESPONSE.each do |code, resp|
      lines = resp.split("\r\n\r\n", 2).first.split("\r\n").drop(1)
      lines.each do |line|
        name = line.split(":", 2).first
        refute_match(/[A-Z]/, name, "ERROR_RESPONSE[#{code}] has uppercase header name: #{line.inspect}")
      end
    end

    Puma::Const.constants(false).each do |const_name|
      val = Puma::Const.const_get(const_name)
      next unless val.is_a?(String)
      next unless val.include?(":") && val.end_with?(": ", "\r\n")

      lines = val.start_with?("HTTP/1.") ? val.split("\r\n\r\n", 2).first.split("\r\n").drop(1) : val.split("\r\n")
      lines.each do |line|
        next unless line.include?(":")

        name = line.split(":", 2).first
        refute_match(/[A-Z]/, name, "Puma::Const::#{const_name} has uppercase header name: #{val.inspect}")
      end
    end
  end

  def test_lowercase_response_headers_guard
    assert_raises(RuntimeError) do
      LowercaseResponseHeadersGuard.assert_lowercase_headers!("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
    end

    assert_nil LowercaseResponseHeadersGuard.assert_lowercase_headers!(
      "HTTP/1.1 200 OK\r\netag: \"ABC\"\r\ncontent-length: 0\r\n\r\n"
    )
  end
end
