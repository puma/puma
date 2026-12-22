# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/test_puma/puma_socket"

class TestPersistent < PumaTest
  parallelize_me!

  include ::TestPuma::PumaSocket

  HOST = "127.0.0.1"

  def setup
    @body = ["Hello"]

    @valid_request  = "GET / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\n\r\n"

    @valid_response = <<~RESP.gsub("\n", "\r\n").rstrip
      HTTP/1.1 200 OK
      x-header: Works
      content-length: 5

      Hello
    RESP

    @close_request  = "GET / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n"
    @http10_request = "GET / HTTP/1.0\r\nHost: test.com\r\nContent-Type: text/plain\r\n\r\n"
    @keep_request   = "GET / HTTP/1.0\r\nHost: test.com\r\nContent-Type: text/plain\r\nConnection: Keep-Alive\r\n\r\n"

    @valid_post    = "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello"
    @valid_no_body  = "GET / HTTP/1.1\r\nHost: test.com\r\nX-Status: 204\r\nContent-Type: text/plain\r\n\r\n"

    @headers = { "X-Header" => "Works" }
    @inputs = []

    @simple = lambda do |env|
      @inputs << env['rack.input']
      status = Integer(env['HTTP_X_STATUS'] || 200)
      [status, @headers, @body]
    end

    opts = {min_thread: 1, max_threads: 1, date_header: false}
    @server = Puma::Server.new @simple, nil, opts
    @bind_port = (@server.add_tcp_listener HOST, 0).addr[1]
    @server.run
  end

  def teardown
    @server.stop(true)
  end

  def test_one_with_content_length
    response = send_http_read_response @valid_request

    assert_equal @valid_response, response
  end

  def test_two_back_to_back
    socket = send_http @valid_request
    response = socket.read_response

    assert_equal @valid_response, response

    response = socket.req_write(@valid_request).read_response

    assert_equal @valid_response, response
  end

  def test_post_then_get
    socket = send_http @valid_post
    response = socket.read_response

    expected = <<~RESP.gsub("\n", "\r\n").rstrip
      HTTP/1.1 200 OK
      x-header: Works
      content-length: 5

      Hello
    RESP

    assert_equal expected, response

    response = socket.req_write(@valid_request).read_response

    assert_equal @valid_response, response
  end

  def test_no_body_then_get
    socket = send_http @valid_no_body
    response = socket.read_response
    assert_equal "HTTP/1.1 204 No Content\r\nx-header: Works\r\n\r\n", response

    response = socket.send_http(@valid_request).read_response

    assert_equal @valid_response, response
  end

  def test_chunked
    @body << "Chunked"
    @body = @body.to_enum

    response = send_http_read_response @valid_request

    assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\ntransfer-encoding: chunked\r\n\r\n" \
      "5\r\nHello\r\n7\r\nChunked\r\n0\r\n\r\n", response
  end

  def test_chunked_with_empty_part
    @body << ""
    @body << "Chunked"
    @body = @body.to_enum

    response = send_http_read_response @valid_request

    assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\ntransfer-encoding: chunked\r\n\r\n" \
      "5\r\nHello\r\n7\r\nChunked\r\n0\r\n\r\n", response
  end

  def test_no_chunked_in_http10
    @body << "Chunked"
    @body = @body.to_enum

    response = send_http(GET_10).read

    assert_equal "HTTP/1.0 200 OK\r\nx-header: Works\r\n\r\n" \
      "HelloChunked", response
  end

  def test_hex
    str = "This is longer and will be in hex"
    @body << str
    @body = @body.to_enum

    response = send_http_read_response @valid_request

    assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\ntransfer-encoding: chunked\r\n\r\n" \
      "5\r\nHello\r\n#{str.size.to_s(16)}\r\n#{str}\r\n0\r\n\r\n", response
  end

  def test_client11_close
    response = send_http_read_response @close_request

    assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\nconnection: close\r\ncontent-length: 5\r\n\r\n" \
      "Hello", response
  end

  def test_client10_close
    response = send_http_read_response GET_10

    assert_equal "HTTP/1.0 200 OK\r\nx-header: Works\r\ncontent-length: 5\r\n\r\n" \
      "Hello", response
  end

  def test_one_with_keep_alive_header
    response = send_http_read_response @keep_request

    assert_equal "HTTP/1.0 200 OK\r\nx-header: Works\r\nconnection: keep-alive\r\ncontent-length: 5\r\n\r\n" \
      "Hello", response
  end

  def test_persistent_timeout
    @server.instance_variable_set(:@persistent_timeout, 1)

    socket = send_http @valid_request
    response = socket.read_response

    assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\ncontent-length: 5\r\n\r\n" \
      "Hello", response

    assert socket.wait_readable(3), "persistent connection did not time out"

    # EOFError            - Ubuntu & macOS
    # Errno::ECONNABORTED - Windows
    # Errno::ECONNRESET   - TruffleRuby (macOS?)
    assert_raises EOFError, Errno::ECONNABORTED, Errno::ECONNRESET do
      socket.send_http_read_response
    end
  end

  def test_app_sets_content_length
    @body = ["hello", " world"]
    @headers['Content-Length'] = "11"

    response = send_http_read_response @valid_request

    assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\ncontent-length: 11\r\n\r\n" \
      "hello world", response
  end

  def test_allow_app_to_chunk_itself
    @headers = {'Transfer-Encoding' => "chunked" }

    @body = ["5\r\nhello\r\n0\r\n\r\n"]

    response = send_http_read_response @valid_request

    assert_equal "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n" \
      "5\r\nhello\r\n0\r\n\r\n", response
  end

  def test_app_non_chunked_transfer_encoding_is_stripped
    @headers = { 'Transfer-Encoding' => 'gzip' }
    @body = ["hello"]

    response = send_http_read_response @valid_request

    assert_equal "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nhello", response
  end

  def test_app_transfer_encoding_chunked_with_content_length_stripped_te_first
    @headers = { 'Transfer-Encoding' => 'chunked', 'Content-Length' => '5' }
    @body = ["hello"]

    socket = send_http @valid_request
    assert_equal "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nhello", socket.read_response

    @headers = {}
    @body = ["after"]
    socket << @valid_request
    assert_equal "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nafter", socket.read_response
  end

  def test_app_transfer_encoding_chunked_with_content_length_stripped_cl_first
    @headers = { 'Content-Length' => '5', 'Transfer-Encoding' => 'chunked' }
    @body = ["hello"]

    socket = send_http @valid_request
    assert_equal "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nhello", socket.read_response

    @headers = {}
    @body = ["after"]
    socket << @valid_request
    assert_equal "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nafter", socket.read_response
  end

  def test_app_malformed_content_length_ignored_on_keepalive
    @headers = { 'Content-Length' => '2abc' }
    @body = ["hello"]

    socket = send_http @valid_request
    assert_equal "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nhello", socket.read_response

    @headers = {}
    @body = ["after"]
    socket << @valid_request
    assert_equal "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nafter", socket.read_response
  end

  def test_two_requests_in_one_chunk
    @server.instance_variable_set(:@persistent_timeout, 3)

    req = @valid_request.to_s
    req += "GET /second HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\n\r\n"

    response = send_http_read_all req

    assert_equal @valid_response * 2, response
  end

  def test_second_request_not_in_first_req_body
    @server.instance_variable_set(:@persistent_timeout, 3)

    req = @valid_request.to_s
    req += "GET /second HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\n\r\n"

    response = send_http_read_all req

    assert_equal @valid_response * 2, response

    assert_kind_of Puma::NullIO, @inputs[0]
    assert_kind_of Puma::NullIO, @inputs[1]
  end

  def test_keepalive_doesnt_starve_clients
    send_http @valid_request

    c2 = send_http @valid_request

    assert c2.wait_readable(1), "2nd request starved"

    response = c2.read_response

    assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\ncontent-length: 5\r\n\r\n" \
      "Hello", response
  end

  def test_app_connection_close_honored_on_non_101_response
    @server.instance_variable_set(:@persistent_timeout, 3)
    @headers["connection"] = "close"

    req = "#{@valid_request}GET /second HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\n\r\n"
    response = send_http_read_all req

    assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\nconnection: close\r\ncontent-length: 5\r\n\r\n" \
      "Hello", response
    assert_equal 1, @inputs.size
  end

  def test_app_connection_close_not_duplicated_when_client_requests_close
    @headers["Connection"] = "close"

    response = send_http_read_all @close_request

    assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\nconnection: close\r\ncontent-length: 5\r\n\r\n" \
      "Hello", response
  end

  def test_app_connection_close_honored_on_http10_keep_alive
    @headers["connection"] = "close"

    response = send_http_read_all @keep_request

    assert_equal "HTTP/1.0 200 OK\r\nx-header: Works\r\nconnection: close\r\ncontent-length: 5\r\n\r\n" \
      "Hello", response
  end

  def test_app_connection_hop_header_preserved
    @headers["connection"] = "x-foo"
    @headers["x-foo"] = "bar"

    response = send_http_read_all @close_request

    assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\nconnection: x-foo\r\nx-foo: bar\r\nconnection: close\r\ncontent-length: 5\r\n\r\n" \
      "Hello", response
  end

  def test_long_single_element_array_body_truncated_to_content_length
    @server.instance_variable_set(:@persistent_timeout, 3)
    responses = [
      [200, { "Content-Length" => "5" }, ["helloworld"]],
      [200, { "Content-Length" => "6" }, ["second"]],
    ]
    @server.app = lambda do |env|
      @inputs << env['rack.input']
      responses.shift
    end

    req = "#{@valid_request}GET /second HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\n\r\n"
    response = send_http_read_all req

    assert_equal "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nhello" \
      "HTTP/1.1 200 OK\r\ncontent-length: 6\r\n\r\nsecond", response
    assert_equal 2, @inputs.size
  end

  def test_long_multi_element_array_body_truncated_to_content_length
    @server.instance_variable_set(:@persistent_timeout, 3)
    responses = [
      [200, { "Content-Length" => "5" }, ["hel", "low", "orld"]],
      [200, { "Content-Length" => "6" }, ["second"]],
    ]
    @server.app = lambda do |env|
      @inputs << env['rack.input']
      responses.shift
    end

    req = "#{@valid_request}GET /second HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\n\r\n"
    response = send_http_read_all req

    assert_equal "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nhello" \
      "HTTP/1.1 200 OK\r\ncontent-length: 6\r\n\r\nsecond", response
    assert_equal 2, @inputs.size
  end

  def test_long_enumerable_body_truncated_to_content_length
    @headers["Content-Length"] = "5"
    @body = ["hel", "loworld"].to_enum

    response = send_http_read_all @close_request

    assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\nconnection: close\r\ncontent-length: 5\r\n\r\n" \
      "hello", response
  end

  def test_short_array_body_closes_connection_and_skips_pipelined_request
    @headers["Content-Length"] = "10"
    @body = ["hello"]

    req = "#{@valid_request}GET /second HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\n\r\n"
    response = send_http_read_all req

    assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\ncontent-length: 10\r\n\r\nhello", response
    assert_equal 1, @inputs.size
  end

  def test_short_empty_array_body_closes_connection
    @headers["Content-Length"] = "10"
    @body = []

    req = "#{@valid_request}GET /second HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\n\r\n"
    response = send_http_read_all req

    assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\ncontent-length: 10\r\n\r\n", response
    assert_equal 1, @inputs.size
  end

  def test_short_enumerable_body_closes_connection
    @headers["Content-Length"] = "10"
    @body = ["hello"].to_enum

    req = "#{@valid_request}GET /second HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\n\r\n"
    response = send_http_read_all req

    assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\ncontent-length: 10\r\n\r\nhello", response
    assert_equal 1, @inputs.size
  end

  def test_long_body_reports_to_lowlevel_error_handler
    reported = []
    @server.options[:lowlevel_error_handler] = ->(err, env) { reported << [err, env] }
    @headers["Content-Length"] = "5"
    @body = ["helloworld"]

    response = send_http_read_all @close_request

    assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\nconnection: close\r\ncontent-length: 5\r\n\r\n" \
      "hello", response
    assert_equal 1, reported.size
    assert_match(/exceeded declared Content-Length \(5 bytes\)/, reported[0][0].message)
    assert_equal "/", reported[0][1]["PATH_INFO"]
  end
end
