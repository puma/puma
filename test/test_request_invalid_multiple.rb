# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"

# Black-box end-to-end tests for malformed HTTP requests, RFC 9112 smuggling
# rejections, size limits (413 / 414), unsupported methods (501), and clean
# connection closure without processing any smuggled trailing request.
class TestRequestInvalidMultiple < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  GET_11 = "GET / HTTP/1.1\r\nHost: test.com\r\n\r\n"

  ECHO_CONFIG = <<~'RUBY'
    date_header false
    app do |env|
      body = env["rack.input"] ? env["rack.input"].read : ""
      payload = "PATH=#{env["PATH_INFO"]} QUERY=#{env["QUERY_STRING"]} HOST=#{env["HTTP_HOST"]} BODY=#{body}"
      [200, { "content-type" => "text/plain" }, [payload]]
    end
  RUBY

  def assert_rejected_and_closed(server, raw_request, expected_status: 400)
    socket = server.connect
    socket.write(raw_request)
    response = socket.read_response(timeout: 5)

    assert_equal expected_status, response.status,
      "Expected #{expected_status} for #{raw_request.byteslice(0, 120).inspect}, got #{response.status_line.inspect}"
    assert_lowercase_wire_headers response
    assert socket.closed_by_peer?(timeout: 3),
      "Server must close connection after rejecting malformed request with #{expected_status}"
    response
  end

  def test_host_header_rules_for_http11
    with_puma_server(config: ECHO_CONFIG) do |server|
      assert_rejected_and_closed(server, "GET / HTTP/1.1\r\n\r\n", expected_status: 400)

      # RFC 9112 §3.2 permits an empty Host header when the target URI has no authority.
      empty_host = server.request("GET / HTTP/1.1\r\nHost:\r\nConnection: close\r\n\r\n")
      assert_equal 200, empty_host.status
      assert_includes empty_host.body, "HOST= "

      whitespace_host = server.request("GET / HTTP/1.1\r\nHost: \r\nConnection: close\r\n\r\n")
      assert_equal 200, whitespace_host.status
      assert_includes whitespace_host.body, "HOST= "
    end
  end

  def test_rejects_unescaped_path_chars_fragments_and_malformed_percent_encoding
    with_puma_server(config: ECHO_CONFIG) do |server|
      ["{", "}", "`", "\\"].each do |char|
        assert_rejected_and_closed(
          server,
          "GET /path#{char}here HTTP/1.1\r\nHost: test.com\r\n\r\n",
          expected_status: 400
        )
      end

      [
        "GET /admin# HTTP/1.1\r\nHost: test.com\r\n\r\n",
        "GET /items?a=1#frag HTTP/1.1\r\nHost: test.com\r\n\r\n",
        "GET http://test.com/p#frag HTTP/1.1\r\nHost: test.com\r\n\r\n",
        "GET /bad%ZZpath HTTP/1.1\r\nHost: test.com\r\n\r\n",
        "GET /bad%2 HTTP/1.1\r\nHost: test.com\r\n\r\n"
      ].each do |bad_req|
        assert_rejected_and_closed(server, bad_req, expected_status: 400)
      end

      # Percent-encoded '#' and malformed percent escapes in query strings remain valid.
      encoded_hash = server.request("GET /a%23b?c=%23d HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, encoded_hash.status
      assert_includes encoded_hash.body, "PATH=/a%23b QUERY=c=%23d "

      malformed_query = server.request("GET /ok?search=%27%%27 HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, malformed_query.status
      assert_includes malformed_query.body, "PATH=/ok QUERY=search=%27%%27 "
    end
  end

  def test_oversize_request_target_and_absolute_form_limits_return_414_including_on_keep_alive
    with_puma_server(config: ECHO_CONFIG) do |server|
      # Keep-alive followed by oversize path
      socket = server.connect
      socket.write(GET_11)
      assert_equal 200, socket.read_response.status

      socket.write("GET /#{'a' * 8_500} HTTP/1.1\r\nHost: test.com\r\n\r\n")
      oversize_resp = socket.read_response
      assert_equal 414, oversize_resp.status
      assert socket.closed_by_peer?

      # Absolute-form path > 8192 and query > 10240 both return 414
      assert_rejected_and_closed(
        server,
        "GET http://test.com/#{'a' * 8_192} HTTP/1.1\r\nHost: test.com\r\n\r\n",
        expected_status: 414
      )
      assert_rejected_and_closed(
        server,
        "GET http://test.com/p?#{'a' * 10_241} HTTP/1.1\r\nHost: test.com\r\n\r\n",
        expected_status: 414
      )
    end
  end

  def test_rejects_malformed_content_length_and_smuggling_combinations
    with_puma_server(config: ECHO_CONFIG) do |server|
      # Keep-alive followed by fractional Content-Length
      socket = server.connect
      socket.write(GET_11)
      assert_equal 200, socket.read_response.status
      socket.write("GET / HTTP/1.1\r\nHost: test.com\r\nContent-Length: 5.01\r\n\r\nHello")
      assert_equal 400, socket.read_response.status
      assert socket.closed_by_peer?

      smuggling_requests = [
        # Content-Length + Transfer-Encoding smuggling in both header orders
        "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nGET /smuggled HTTP/1.1\r\nHost: test.com\r\n\r\n",
        "POST / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n0\r\n\r\nGET /smuggled HTTP/1.1\r\nHost: test.com\r\n\r\n",
        # Multiple Content-Length headers
        "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nhello",
        # Empty, signed, or non-numeric Content-Length
        "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length:\r\n\r\n",
        "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length: +5\r\n\r\nhello",
        "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length: -5\r\n\r\nhello",
        "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length: 5abc\r\n\r\nhello",
        # Bare LF newline smuggling in headers
        "GET / HTTP/1.1\r\nHost: test.com\r\nDummy: x\nDummy2: y\r\n\r\n",
        # CRLF trailer smuggling in chunked request
        "POST / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n0\r\nX-Trailer: a\nX-Smuggled: b\r\n\r\n",
        # Invalid chunk size and invalid chunk data terminator
        "POST / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n\r\nZZ\r\nhello\r\n0\r\n\r\n",
        "POST / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhelloXX0\r\n\r\n"
      ]

      smuggling_requests.each do |raw_request|
        assert_rejected_and_closed(server, raw_request, expected_status: 400)
      end

      # Verify server stays healthy after rejecting all malformed requests.
      healthy = server.request("GET /healthy HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, healthy.status
      assert_includes healthy.body, "PATH=/healthy"
    end
  end

  def assert_large_payload_rejected_and_closed(server, raw_request, expected_status: 400)
    socket = server.connect
    reset_during_io = false
    response = nil

    begin
      socket.write(raw_request)
      response = socket.read_response(timeout: 5)
    rescue Errno::EPIPE, Errno::ECONNRESET, Errno::ECONNABORTED, IOError
      # On Windows (and occasionally Unix) the peer closes the socket with
      # unread client bytes still queued, causing a TCP RST before the client
      # finishes writing or reading the error response.
      reset_during_io = true
    end

    unless reset_during_io
      assert_equal expected_status, response.status
      assert_lowercase_wire_headers response
    end
    assert socket.closed_by_peer?(timeout: 3)
  end

  def test_oversized_chunked_extension_and_trailer_are_rejected
    with_puma_server(config: ECHO_CONFIG) do |server|
      # Oversized chunk extension line (>4 KiB)
      oversized_ext =
        "POST / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n\r\n" \
        "1;#{'a' * 5_000}\r\nx\r\n0\r\n\r\n"
      assert_rejected_and_closed(server, oversized_ext, expected_status: 400)

      # Oversized chunked trailer (>112 KiB)
      oversized_trailer =
        "POST / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n\r\n" \
        "1\r\na\r\n0\r\nX-Big: #{'t' * (115 * 1024)}\r\n\r\n"
      assert_large_payload_rejected_and_closed(server, oversized_trailer, expected_status: 400)

      healthy = server.request("GET /after-big-trailer HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, healthy.status
      assert_includes healthy.body, "PATH=/after-big-trailer"
    end
  end

  def test_http_content_length_limit_rejects_fixed_and_chunked_bodies_with_413
    config = <<~'RUBY'
      date_header false
      http_content_length_limit 100_000
      lowlevel_error_handler do |err, _env|
        warn "UNEXPECTED_LOWLEVEL:#{err.message}"
        [500, {}, ["error"]]
      end
      app { |_env| [200, {}, ["Hello World"]] }
    RUBY

    with_puma_server(config: config) do |server|
      # Fixed Content-Length over limit
      cl_resp = assert_rejected_and_closed(
        server,
        "POST / HTTP/1.1\r\nHost: test.com\r\nConnection: Keep-Alive\r\nContent-Length: 200000\r\n\r\n",
        expected_status: 413
      )
      assert_equal "close", cl_resp.header("connection")

      # Chunked body exceeding limit
      chunk_data = "a" * 20_000
      chunk = "#{chunk_data.bytesize.to_s(16)}\r\n#{chunk_data}\r\n"
      chunked_req =
        "POST / HTTP/1.1\r\nHost: test.com\r\nConnection: Keep-Alive\r\n" \
        "Transfer-Encoding: chunked\r\n\r\n#{chunk * 10}0\r\n\r\n"

      socket = server.connect
      begin
        socket.write(chunked_req)
      rescue Errno::EPIPE, Errno::ECONNRESET, Errno::ECONNABORTED, IOError
        # Server may close the socket as soon as the limit is exceeded while writing.
      end

      unless Puma::IS_WINDOWS
        chunked_resp = socket.read_response(timeout: 5)
        assert_equal 413, chunked_resp.status
        assert_equal "close", chunked_resp.header("connection")
      end
      assert socket.closed_by_peer?(timeout: 3)
      refute_includes server.stderr, "UNEXPECTED_LOWLEVEL:"
    end
  end

  def test_oversized_request_headers_and_bad_request_lines_are_rejected
    with_puma_server(config: ECHO_CONFIG) do |server|
      assert_rejected_and_closed(server, "GET /test HTTP/BAD\r\n\r\n", expected_status: 400)
      assert_rejected_and_closed(server, "GET : HTTP/1.1\r\nHost: test.com\r\n\r\n", expected_status: 400)

      # Header block exceeding 112 KiB (MAX_HEADER) must be rejected without crashing the server.
      oversized_headers = "GET /test HTTP/1.1\r\nHost: test.com\r\n" + ("X-Big: stuff\r\n" * 10_000) + "\r\n"
      assert_large_payload_rejected_and_closed(server, oversized_headers, expected_status: 400)

      healthy = server.request("GET /after-big-headers HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, healthy.status
      assert_includes healthy.body, "PATH=/after-big-headers"
    end
  end

  def test_supported_http_methods_default_custom_and_any
    # Default accepts RFC methods including PATCH and rejects unknown methods with 501 Not Implemented
    with_puma_server(config: ECHO_CONFIG) do |server|
      patch_resp = server.request("PATCH /patch HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, patch_resp.status
      assert_includes patch_resp.body, "PATH=/patch"

      resp = assert_rejected_and_closed(
        server,
        "FOOBAR / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
        expected_status: 501
      )
      assert_equal "HTTP/1.1 501 Not Implemented", resp.status_line
    end

    # Custom allowlist accepts listed method and rejects unlisted method
    custom_config = <<~'RUBY'
      date_header false
      supported_http_methods %w[GET CUSTOM]
      app { |env| [200, {}, [env["REQUEST_METHOD"]]] }
    RUBY

    with_puma_server(config: custom_config) do |server|
      allowed = server.request("CUSTOM / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, allowed.status
      assert_equal "CUSTOM", allowed.body

      assert_rejected_and_closed(
        server,
        "POST / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
        expected_status: 501
      )
    end

    # :any accepts arbitrary RFC token methods
    any_config = <<~'RUBY'
      date_header false
      supported_http_methods :any
      app { |env| [200, {}, [env["REQUEST_METHOD"]]] }
    RUBY

    with_puma_server(config: any_config) do |server|
      resp = server.request("FOOBAR / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, resp.status
      assert_equal "FOOBAR", resp.body
    end

    # Empty allowlist is rejected cleanly at startup by configuration validation
    empty_config = <<~'RUBY'
      supported_http_methods []
      app { |env| [200, {}, [env["REQUEST_METHOD"]]] }
    RUBY

    with_puma_server(config: empty_config, wait_for_boot: false) do |server|
      status = server.wait_for_exit(timeout: Puma::IS_JRUBY ? 25 : 5)
      refute_nil status
      refute_equal 0, status.exitstatus
      assert_includes server.stderr, "supported_http_methods"
    end
  end

  def test_production_environment_does_not_leak_backtraces_on_parse_or_app_errors
    config = <<~'RUBY'
      date_header false
      app do |env|
        raise "secret app crash" if env["PATH_INFO"] == "/boom"
        [200, {}, ["ok"]]
      end
    RUBY

    with_puma_server(config: config, environment: "production") do |server|
      bad_req = assert_rejected_and_closed(
        server,
        "GET / HTTP/1.1\r\nBad Header\r\n\r\n",
        expected_status: 400
      )
      refute_includes bad_req.body, "lib/puma"
      refute_includes bad_req.body, "Puma caught this error"

      app_err = server.request("GET /boom HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 500, app_err.status
      refute_includes app_err.body, "secret app crash"
      refute_includes app_err.body, "lib/puma"
    end
  end
end
