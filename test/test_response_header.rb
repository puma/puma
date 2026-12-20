# frozen_string_literal: true

require_relative "helper"
require "puma/events"
require "net/http"
require "nio"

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

  def test_array_content_length_header
    app = ->(_env) { [200, { 'content-type' => 'text/plain', 'content-length' => ['5'] }, ['hello']] }

    server_run(app: app)
    data = send_http_and_read "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"

    assert_includes data, "HTTP/1.1 200 OK\r\n"
    assert_includes data, "content-length: 5\r\n"
    assert data.end_with?("\r\n\r\nhello")
  end

  def test_malformed_content_length_header_ignored
    ["2abc", "-5", "+5", "", ["2abc"], -1].each do |bad_cl|
      app = ->(_env) { [200, { 'content-type' => 'text/plain', 'content-length' => bad_cl }, ['hello']] }

      @server.app = app
      unless @port
        @port = (@server.add_tcp_listener @host, 0).addr[1]
        @server.run
      end

      data = send_http_and_read "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"

      assert_includes data, "HTTP/1.1 200 OK\r\n", "failed for #{bad_cl.inspect}"
      assert_includes data, "content-length: 5\r\n", "failed for #{bad_cl.inspect}"
      assert data.end_with?("\r\n\r\nhello"), "failed for #{bad_cl.inspect}"
    end
  end

  def test_205_response_forces_zero_content_length_and_no_body
    app = ->(_env) { [205, { 'content-length' => '5' }, ['hello']] }

    server_run(app: app)
    data = send_http_and_read "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"

    assert_includes data, "HTTP/1.1 205 Reset Content\r\n"
    assert_includes data, "content-length: 0\r\n"
    assert data.end_with?("\r\n\r\n")
  end

  def test_205_response_strips_transfer_encoding
    app = ->(_env) { [205, { 'transfer-encoding' => 'chunked' }, ['hello']] }

    server_run(app: app)
    data = send_http_and_read "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"

    assert_includes data, "HTTP/1.1 205 Reset Content\r\n"
    assert_includes data, "content-length: 0\r\n"
    refute_includes data.downcase, "transfer-encoding:"
    assert data.end_with?("\r\n\r\n")
  end

  def test_101_response_without_hijack_sends_no_body_or_content_length
    app = ->(_env) { [101, { 'connection' => 'upgrade', 'upgrade' => 'custom', 'content-length' => '5' }, ['hello']] }

    server_run(app: app)
    data = send_http_and_read "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: upgrade\r\nUpgrade: custom\r\n\r\n"

    assert_includes data, "HTTP/1.1 101 Switching Protocols\r\n"
    refute_includes data.downcase, "content-length:"
    assert data.end_with?("\r\n\r\n")
  end

  def test_early_hints_headers_are_lowercased
    app = ->(env) do
      env['rack.early_hints'].call('Link' => '</app.css>; rel=preload', 'X-Custom-Hint' => 'Val')
      [200, {}, ['Hello']]
    end

    server_run(app: app, early_hints: true)
    data = send_http_and_read "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"

    assert_includes data, "HTTP/1.1 103 Early Hints\r\n"
    assert_includes data, "link: </app.css>; rel=preload\r\n"
    assert_includes data, "x-custom-hint: Val\r\n"
    refute_includes data, "Link:"
    refute_includes data, "X-Custom-Hint:"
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

    # Lowercase header names with uppercase values are allowed
    assert_nil LowercaseResponseHeadersGuard.assert_lowercase_headers!("HTTP/1.1 200 OK\r\netag: \"ABC\"\r\ncontent-length: 0\r\n\r\n")
  end
end
