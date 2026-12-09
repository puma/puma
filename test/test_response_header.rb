# frozen_string_literal: true

require_relative "helper"
require "puma/events"
require "net/http"
require "nio"
require "rack/method_override"

class TestResponseHeader < PumaTest
  parallelize_me!

  # this file has limited response length, so 10kB works.
  CLIENT_SYSREAD_LENGTH = 10_240

  def setup
    @host = "127.0.0.1"

    @ios = []

    @app = ->(env) { [200, {}, [env['rack.url_scheme']]] }

    @log_writer = Puma::LogWriter.strings
    @server = Puma::Server.new @app, ::Puma::Events.new, {log_writer: @log_writer, min_threads: 1, date_header: false}
  end

  def teardown
    @server.stop(true)
    @ios.each { |io| io.close if io && !io.closed? }
  end

  def server_run(app: @app, early_hints: false)
    @server.app = app
    @port = (@server.add_tcp_listener @host, 0).addr[1]
    @server.instance_variable_set(:@early_hints, true) if early_hints
    @server.run
  end

  def send_http_and_read(req)
    send_http(req).sysread CLIENT_SYSREAD_LENGTH
  end

  def send_http(req)
    new_connection << req
  end

  def new_connection
    TCPSocket.new(@host, @port).tap {|sock| @ios << sock}
  end

  def test_head_method_override_suppresses_response_body
    app = Rack::MethodOverride.new(->(_) { [200, {}, ['hello']] })
    server_run app: app

    socket = send_http "POST / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: 0\r\nX-HTTP-Method-Override: HEAD\r\n\r\n"

    assert_equal "HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-length: 5\r\n\r\n", socket.read
  end

  def test_large_single_string_response_keeps_body_out_of_native_buffer
    io_buffer = Puma::IOBuffer.new
    skip 'native response buffer only' unless io_buffer.respond_to?(:flush_to_socket)

    body = 'a' * Puma::Response::BODY_LEN_MAX
    headers = "HTTP/1.1 200 OK\r\n\r\n"
    io_buffer << headers
    writes = []
    socket = TCPSocket.allocate

    io_buffer.stub(:flush_to_socket, ->(*) { flunk 'large body passed to native response buffer' }) do
      @server.stub(:fast_write_str, ->(_socket, bytes) { writes << bytes }) do
        @server.send(:fast_write_response, socket, [body], io_buffer, false, body.bytesize)
      end
    end

    assert_equal headers, writes.first
    assert_same body, writes.last
  end

  def test_path_backed_response_file_closed_on_write_error
    rack_body = Object.new
    rack_body.define_singleton_method(:each) { }
    rack_body.define_singleton_method(:to_path) { __FILE__ }
    reader, writer = IO.pipe
    @ios.concat [reader, writer]
    client = Puma::Client.new(writer, { 'REQUEST_METHOD' => 'GET', 'SERVER_PROTOCOL' => 'HTTP/1.0' })

    [{}, { 'content-length' => File.size(__FILE__).to_s }].each do |headers|
      response_file = nil
      fail_write = lambda do |_socket, body, *_args|
        response_file = body
        raise Errno::EPIPE
      end

      @server.stub(:fast_write_response, fail_write) do
        assert_raises(Errno::EPIPE) do
          @server.prepare_response(200, headers, rack_body, 1, client)
        end
        assert response_file.closed?, 'separately opened response file must be closed'
      end
    ensure
      response_file&.close
    end
  end

  # The header keys must be Strings
  def test_integer_key
    server_run app: ->(env) { [200, { 1 => 'Boo'}, []] }
    data = send_http_and_read "GET / HTTP/1.0\r\n\r\n"

    assert_match(/Puma caught this error/, data)
  end

  # The header must respond to each
  def test_nil_header
    server_run app: ->(env) { [200, nil, []] }
    data = send_http_and_read "GET / HTTP/1.0\r\n\r\n"

    assert_match(/Puma caught this error/, data)
  end

  # The values of the header must be Strings
  def test_integer_value
    server_run app: ->(env) { [200, {'Content-Length' => 500}, []] }
    data = send_http_and_read "GET / HTTP/1.0\r\n\r\n"

    assert_match(/HTTP\/1.0 200 OK\r\ncontent-length: 500\r\n\r\n/, data)
  end

  def assert_ignore_header(name, value, opts={})
    header = { name => value }

    if opts[:early_hints]
      app = ->(env) do
        env['rack.early_hints'].call(header)
        [200, {}, ['Hello']]
      end
    else
      app = -> (env) { [200, header, ['hello']]}
    end

    server_run(app: app, early_hints: opts[:early_hints])
    data = send_http_and_read "GET / HTTP/1.0\r\n\r\n"

    if opts[:early_hints]
      refute_includes data, "HTTP/1.1 103 Early Hints"
    end

    refute_includes data, "#{name}: #{value}"
  end

  # The header must not contain a Status key.
  def test_status_key
    assert_ignore_header("Status", "500")
  end

  # The header key can contain the word status.
  def test_key_containing_status
    server_run app: ->(env) { [200, {'teapot-status' => 'Boiling'}, []] }
    data = send_http_and_read "GET / HTTP/1.0\r\n\r\n"

    assert_match(/HTTP\/1.0 200 OK\r\nteapot-status: Boiling\r\ncontent-length: 0\r\n\r\n/, data)
  end

  # Special headers starting “rack.” are for communicating with the server, and must not be sent back to the client.
  def test_rack_key
    assert_ignore_header("rack.command_to_server_only", "work")
  end

  # The header key can still start with the word rack
  def test_racket_key
    server_run app: ->(env) { [200, {'Racket' => 'Bouncy'}, []] }
    data = send_http_and_read "GET / HTTP/1.0\r\n\r\n"

    assert_match(/HTTP\/1.0 200 OK\r\nracket: Bouncy\r\ncontent-length: 0\r\n\r\n/, data)
  end

  # testing header key must conform rfc token specification
  # i.e. cannot contain non-printable ASCII, DQUOTE or “(),/:;<=>?@[]{}”.
  # Header keys will be set through two ways: Regular and early hints.

  def test_illegal_character_in_key
    assert_ignore_header("\"F\u0000o\u0025(@o}", "Boo")
  end

  def test_illegal_character_in_key_when_early_hints
    assert_ignore_header("\"F\u0000o\u0025(@o}", "Boo", early_hints: true)
  end

  # testing header value can be separated by \n into line, and each line must not contain characters below 037
  # Header values can be set through three ways: Regular, early hints and a special case for overriding content-length

  def test_illegal_character_in_value
    assert_ignore_header("X-header", "First \000Lin\037e")
  end

  def test_illegal_character_in_value_when_early_hints
    assert_ignore_header("X-header", "First \000Lin\037e", early_hints: true)
  end

  def test_illegal_character_in_value_when_override_content_length
    assert_ignore_header("Content-Length", "\037")
  end

  def test_illegal_character_in_value_when_newline
    server_run app: ->(env) { [200, {'X-header' => "First\000 line\nSecond Lin\037e"}, ["Hello"]] }
    data = send_http_and_read "GET / HTTP/1.0\r\n\r\n"

    refute_match("X-header: First\000 line\r\nX-header: Second Lin\037e\r\n", data)
  end

  def test_header_value_array
    server_run app: ->(env) { [200, {'set-cookie' => ['z=1', 'a=2']}, ['Hello']] }
    data = send_http_and_read "GET / HTTP/1.1\r\nHost: test.com\r\n\r\n"

    resp = "HTTP/1.1 200 OK\r\nset-cookie: z=1\r\nset-cookie: a=2\r\ncontent-length: 5\r\n\r\n"
    assert_includes data, resp
  end

  def test_single_line_and_multiline_headers
    headers = {
      'x-custom-single' => 'single-value',
      'x-custom-multi' => "val1\nval2",
      'x-custom-empty' => ''
    }
    server_run app: ->(env) { [200, headers, ['Hello']] }
    data = send_http_and_read "GET / HTTP/1.1\r\nHost: test.com\r\n\r\n"

    assert_includes data, "x-custom-single: single-value\r\n"
    assert_includes data, "x-custom-multi: val1\r\nx-custom-multi: val2\r\n"
    assert_includes data, "x-custom-empty: \r\n"
  end

  def test_multipart_array_body_with_nils
    server_run app: ->(_env) { [200, { 'content-type' => 'text/plain' }, ['hello', nil, ' ', '', 'world']] }
    data = send_http("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n").read

    assert_equal "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\nconnection: close\r\ncontent-length: 11\r\n\r\nhello world", data
  end

  def test_large_multipart_array_body_exceeding_io_buffer_len_max
    part = 'x' * (Puma::Response::IO_BUFFER_LEN_MAX / 4)
    parts = Array.new(6) { part }
    expected_len = part.bytesize * 6
    server_run app: ->(_env) { [200, { 'content-type' => 'text/plain' }, parts] }
    data = send_http("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n").read

    head, body = data.split("\r\n\r\n", 2)
    assert_includes head, "content-length: #{expected_len}"
    assert_equal expected_len, body.bytesize
    assert_equal part * 6, body
  end

  def test_streamed_chunked_body_skips_nil_and_empty_parts
    stream = Object.new
    stream.define_singleton_method(:each) do |&blk|
      blk.call(nil)
      blk.call("")
      blk.call("hello")
      blk.call("")
      blk.call("world!")
    end
    server_run app: ->(_env) { [200, { 'content-type' => 'text/plain' }, stream] }
    data = send_http("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n").read

    expected = "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\nconnection: close\r\ntransfer-encoding: chunked\r\n\r\n" \
               "5\r\nhello\r\n6\r\nworld!\r\n0\r\n\r\n"
    assert_equal expected, data
  end
end
