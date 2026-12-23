# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"

# Black-box end-to-end tests for HTTP/1.0 and HTTP/1.1 persistent connections,
# pipelining, chunked framing, Content-Length boundaries, and connection closure.
class TestPersistent < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  VALID_REQUEST = "GET / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\n\r\n"
  CLOSE_REQUEST = "GET / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n"
  HTTP10_REQUEST = "GET / HTTP/1.0\r\nHost: test.com\r\nContent-Type: text/plain\r\n\r\n"
  HTTP10_KEEP_ALIVE_REQUEST =
    "GET / HTTP/1.0\r\nHost: test.com\r\nContent-Type: text/plain\r\nConnection: Keep-Alive\r\n\r\n"
  VALID_POST =
    "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello"

  VALID_RESPONSE = "HTTP/1.1 200 OK\r\nx-header: Works\r\ncontent-length: 5\r\n\r\nHello"

  STANDARD_CONFIG = <<~RUBY
    date_header false
    app do |env|
      status = Integer(env["HTTP_X_STATUS"] || 200)
      body = status == 204 ? [] : ["Hello"]
      [status, { "X-Header" => "Works" }, body]
    end
  RUBY

  def test_one_with_content_length
    with_puma_server(config: STANDARD_CONFIG) do |server|
      response = server.request(VALID_REQUEST)

      assert_equal VALID_RESPONSE, response.raw
    end
  end

  def test_two_back_to_back
    with_puma_server(config: STANDARD_CONFIG) do |server|
      socket = server.connect
      socket.write(VALID_REQUEST)
      assert_equal VALID_RESPONSE, socket.read_response.raw

      socket.write(VALID_REQUEST)
      assert_equal VALID_RESPONSE, socket.read_response.raw
    end
  end

  def test_post_then_get
    with_puma_server(config: STANDARD_CONFIG) do |server|
      socket = server.connect
      socket.write(VALID_POST)
      assert_equal VALID_RESPONSE, socket.read_response.raw

      socket.write(VALID_REQUEST)
      assert_equal VALID_RESPONSE, socket.read_response.raw
    end
  end

  def test_no_body_then_get
    with_puma_server(config: STANDARD_CONFIG) do |server|
      socket = server.connect
      socket.write("GET / HTTP/1.1\r\nHost: test.com\r\nX-Status: 204\r\nContent-Type: text/plain\r\n\r\n")
      assert_equal "HTTP/1.1 204 No Content\r\nx-header: Works\r\n\r\n", socket.read_response.raw

      socket.write(VALID_REQUEST)
      assert_equal VALID_RESPONSE, socket.read_response.raw
    end
  end

  def test_chunked_enumerable_bodies_and_http10_non_chunked
    long_str = "This is longer and will be in hex"
    config = <<~RUBY
      date_header false
      app do |env|
        case env["PATH_INFO"]
        when "/chunked"
          [200, { "X-Header" => "Works" }, ["Hello", "Chunked"].to_enum]
        when "/chunked-empty"
          [200, { "X-Header" => "Works" }, ["Hello", "", "Chunked"].to_enum]
        when "/hex"
          [200, { "X-Header" => "Works" }, ["Hello", #{long_str.inspect}].to_enum]
        when "/empty-enum"
          [200, { "X-Header" => "Works" }, [].to_enum]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      chunked = server.request("GET /chunked HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal(
        "HTTP/1.1 200 OK\r\nx-header: Works\r\ntransfer-encoding: chunked\r\n\r\n" \
        "5\r\nHello\r\n7\r\nChunked\r\n0\r\n\r\n",
        chunked.raw
      )

      chunked_empty = server.request("GET /chunked-empty HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal(
        "HTTP/1.1 200 OK\r\nx-header: Works\r\ntransfer-encoding: chunked\r\n\r\n" \
        "5\r\nHello\r\n7\r\nChunked\r\n0\r\n\r\n",
        chunked_empty.raw
      )

      http10 = server.request("GET /chunked HTTP/1.0\r\n\r\n")
      assert_equal "HTTP/1.0 200 OK\r\nx-header: Works\r\n\r\nHelloChunked", http10.raw

      hex = server.request("GET /hex HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal(
        "HTTP/1.1 200 OK\r\nx-header: Works\r\ntransfer-encoding: chunked\r\n\r\n" \
        "5\r\nHello\r\n#{long_str.bytesize.to_s(16)}\r\n#{long_str}\r\n0\r\n\r\n",
        hex.raw
      )

      empty_enum = server.request("GET /empty-enum HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal(
        "HTTP/1.1 200 OK\r\nx-header: Works\r\ntransfer-encoding: chunked\r\n\r\n0\r\n\r\n",
        empty_enum.raw
      )
    end
  end

  def test_http11_and_http10_connection_header_variants
    with_puma_server(config: STANDARD_CONFIG) do |server|
      # HTTP/1.1 Connection: close
      close_resp = server.request(CLOSE_REQUEST)
      assert_equal(
        "HTTP/1.1 200 OK\r\nx-header: Works\r\nconnection: close\r\ncontent-length: 5\r\n\r\nHello",
        close_resp.raw
      )

      # HTTP/1.1 close with other tokens, repeated headers, and mixed casing
      [
        "Connection: keep-alive, close\r\n",
        "Connection: keep-alive\r\nConnection: close\r\n",
        "Connection: Close\r\n",
        "Connection: Keep-Alive, ClOsE\r\n"
      ].each do |conn_hdr|
        socket = server.connect
        socket.write("GET / HTTP/1.1\r\nHost: test.com\r\n#{conn_hdr}\r\n")
        resp = socket.read_response
        assert_equal "close", resp.header("connection"), "Expected close for #{conn_hdr.inspect}"
        assert socket.closed_by_peer?, "Expected server to close socket for #{conn_hdr.inspect}"
      end

      # HTTP/1.1 token merely containing "close" as a substring stays keep-alive
      socket = server.connect
      socket.write("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: x-close\r\n\r\n")
      first = socket.read_response
      assert_nil first.header("connection")
      socket.write(VALID_REQUEST)
      assert_equal VALID_RESPONSE, socket.read_response.raw

      # HTTP/1.0 default close vs explicit Keep-Alive
      http10_close = server.request(HTTP10_REQUEST)
      assert_equal "HTTP/1.0 200 OK\r\nx-header: Works\r\ncontent-length: 5\r\n\r\nHello", http10_close.raw

      socket10 = server.connect
      socket10.write(HTTP10_KEEP_ALIVE_REQUEST)
      keep_resp = socket10.read_response
      assert_equal(
        "HTTP/1.0 200 OK\r\nx-header: Works\r\nconnection: keep-alive\r\ncontent-length: 5\r\n\r\nHello",
        keep_resp.raw
      )
      socket10.write(HTTP10_REQUEST)
      assert_equal "Hello", socket10.read_response.body
    end
  end

  def test_http10_keep_alive_closes_when_body_length_is_unknown
    config = <<~RUBY
      date_header false
      app do |env|
        if env["PATH_INFO"] == "/unknown"
          [200, {}, ["streamed"].to_enum]
        else
          [200, { "content-length" => "5" }, ["known"]]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      socket = server.connect
      socket.write("GET /unknown HTTP/1.0\r\nConnection: Keep-Alive\r\n\r\n")
      resp = socket.read_response
      assert_equal "streamed", resp.body
      assert_nil resp.header("connection")
      assert socket.closed_by_peer?, "HTTP/1.0 keep-alive with unknown body length must close"

      known_socket = server.connect
      known_socket.write("GET /known HTTP/1.0\r\nConnection: Keep-Alive\r\n\r\n")
      known = known_socket.read_response
      assert_equal "keep-alive", known.header("connection")
      known_socket.write("GET /known HTTP/1.0\r\n\r\n")
      assert_equal "known", known_socket.read_response.body
    end
  end

  def test_enable_keep_alives_false_disables_persistence
    config = <<~RUBY
      date_header false
      enable_keep_alives false
      app { |_env| [200, {}, ["Hello"]] }
    RUBY

    with_puma_server(config: config) do |server|
      socket = server.connect
      socket.write(VALID_REQUEST)
      response = socket.read_response

      assert_equal "close", response.header("connection")
      assert_equal "Hello", response.body
      assert socket.closed_by_peer?, "Server must close connection when enable_keep_alives is false"
    end
  end

  def test_max_keep_alive_closes_connection_after_limit
    config = <<~RUBY
      date_header false
      max_keep_alive 3
      app { |env| [200, {}, [env["PATH_INFO"]]] }
    RUBY

    with_puma_server(config: config) do |server|
      socket = server.connect

      socket.write("GET /1 HTTP/1.1\r\nHost: test.com\r\n\r\n")
      r1 = socket.read_response
      assert_equal "/1", r1.body
      assert_nil r1.header("connection")

      socket.write("GET /2 HTTP/1.1\r\nHost: test.com\r\n\r\n")
      r2 = socket.read_response
      assert_equal "/2", r2.body
      assert_nil r2.header("connection")

      socket.write("GET /3 HTTP/1.1\r\nHost: test.com\r\n\r\n")
      r3 = socket.read_response
      assert_equal "/3", r3.body
      assert_equal "close", r3.header("connection")
      assert socket.closed_by_peer?, "Socket should close after max_keep_alive requests"
    end
  end

  def test_persistent_timeout_closes_idle_keep_alive_connection
    config = <<~RUBY
      date_header false
      persistent_timeout 1
      app { |_env| [200, { "X-Header" => "Works" }, ["Hello"]] }
    RUBY

    with_puma_server(config: config) do |server|
      socket = server.connect
      socket.write(VALID_REQUEST)
      assert_equal VALID_RESPONSE, socket.read_response.raw

      assert socket.closed_by_peer?(timeout: 4), "Persistent connection did not time out"
    end
  end

  def test_app_content_length_and_transfer_encoding_normalization_on_keep_alive
    config = <<~RUBY
      date_header false
      app do |env|
        case env["PATH_INFO"]
        when "/app-cl"
          [200, { "X-Header" => "Works", "Content-Length" => "11" }, ["hello", " world"]]
        when "/self-chunked"
          [200, { "Transfer-Encoding" => "chunked" }, ["5\\r\\nhello\\r\\n0\\r\\n\\r\\n"]]
        when "/non-chunked-te"
          [200, { "Transfer-Encoding" => "gzip" }, ["hello"]]
        when "/te-then-cl"
          [200, { "Transfer-Encoding" => "chunked", "Content-Length" => "5" }, ["hello"]]
        when "/cl-then-te"
          [200, { "Content-Length" => "5", "Transfer-Encoding" => "chunked" }, ["hello"]]
        when "/malformed-cl"
          [200, { "Content-Length" => "2abc" }, ["hello"]]
        when "/after"
          [200, {}, ["after"]]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      app_cl = server.request("GET /app-cl HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\ncontent-length: 11\r\n\r\nhello world", app_cl.raw

      self_chunked = server.request("GET /self-chunked HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal(
        "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n",
        self_chunked.raw
      )

      non_chunked = server.request("GET /non-chunked-te HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nhello", non_chunked.raw

      %w[/te-then-cl /cl-then-te /malformed-cl].each do |path|
        socket = server.connect
        socket.write("GET #{path} HTTP/1.1\r\nHost: test.com\r\n\r\n")
        first = socket.read_response
        assert_equal "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nhello", first.raw

        socket.write("GET /after HTTP/1.1\r\nHost: test.com\r\n\r\n")
        second = socket.read_response
        assert_equal "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nafter", second.raw
      end
    end
  end

  def test_pipelined_requests_do_not_bleed_into_first_request_body
    config = <<~RUBY
      date_header false
      app do |env|
        body = env["rack.input"] ? env["rack.input"].read : ""
        [200, { "X-Path" => env["PATH_INFO"] }, ["len=\#{body.bytesize}"]]
      end
    RUBY

    with_puma_server(config: config) do |server|
      socket = server.connect
      socket.write(
        "GET /first HTTP/1.1\r\nHost: test.com\r\n\r\n" \
        "GET /second HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"
      )

      first = socket.read_response
      second = socket.read_response

      assert_equal "/first", first.header("x-path")
      assert_equal "len=0", first.body
      assert_equal "/second", second.header("x-path")
      assert_equal "len=0", second.body
    end
  end

  def test_keepalive_doesnt_starve_other_clients_with_single_thread
    with_puma_server(config: STANDARD_CONFIG, threads: "1:1") do |server|
      idle_socket = server.connect
      idle_socket.write(VALID_REQUEST)
      assert_equal VALID_RESPONSE, idle_socket.read_response.raw

      # Leave idle_socket open without closing; a second client must still be served immediately.
      second = server.request(VALID_REQUEST, timeout: 3)
      assert_equal VALID_RESPONSE, second.raw
    end
  end

  def test_app_connection_header_stripped_on_non_101_response
    config = <<~RUBY
      date_header false
      count = 0
      app do |env|
        count += 1
        case env["PATH_INFO"]
        when "/close"
          [200, { "X-Header" => "Works", "connection" => "close", "x-count" => count.to_s }, ["Hello"]]
        when "/close-upper"
          [200, { "X-Header" => "Works", "Connection" => "close" }, ["Hello"]]
        when "/array"
          [200, { "X-Header" => "Works", "connection" => ["keep-alive", "close"] }, ["Hello"]]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      # Non-101 app Connection: close is stripped; pipelined keep-alive requests both succeed
      socket = server.connect
      socket.write(
        "GET /close HTTP/1.1\r\nHost: test.com\r\n\r\n" \
        "GET /close HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"
      )
      first = socket.read_response
      second = socket.read_response

      assert_equal "HTTP/1.1 200 OK\r\nx-header: Works\r\nx-count: 1\r\ncontent-length: 5\r\n\r\nHello", first.raw
      assert_equal(
        "HTTP/1.1 200 OK\r\nx-header: Works\r\nx-count: 2\r\nconnection: close\r\ncontent-length: 5\r\n\r\nHello",
        second.raw
      )

      # Array Connection header is ignored on non-101 responses
      array_resp = server.request("GET /array HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal VALID_RESPONSE, array_resp.raw

      # App Connection: close is stripped when client also requests Connection: close
      client_close = server.request("GET /close-upper HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal(
        "HTTP/1.1 200 OK\r\nx-header: Works\r\nconnection: close\r\ncontent-length: 5\r\n\r\nHello",
        client_close.raw
      )

      # Stripped on HTTP/1.0 Keep-Alive; Puma emits connection: keep-alive and reuses the socket
      http10_socket = server.connect
      http10_socket.write("GET /close HTTP/1.0\r\nHost: test.com\r\nConnection: Keep-Alive\r\n\r\n")
      http10_resp = http10_socket.read_response
      assert_equal "HTTP/1.0 200 OK", http10_resp.status_line
      assert_equal ["keep-alive"], http10_resp.header_values("connection")
      http10_socket.write("GET /array HTTP/1.0\r\nHost: test.com\r\n\r\n")
      assert_equal "Hello", http10_socket.read_response.body
    end
  end

  def test_body_longer_than_content_length_is_truncated_and_preserves_pipelining
    config = <<~RUBY
      date_header false
      app do |env|
        case env["PATH_INFO"]
        when "/single-array"
          [200, { "Content-Length" => "5" }, ["helloworld"]]
        when "/multi-array"
          [200, { "Content-Length" => "5" }, ["hel", "low", "orld"]]
        when "/enum"
          [200, { "Content-Length" => "5" }, ["hel", "loworld"].to_enum]
        when "/second"
          [200, { "Content-Length" => "6" }, ["second"]]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      %w[/single-array /multi-array /enum].each do |path|
        socket = server.connect
        socket.write(
          "GET #{path} HTTP/1.1\r\nHost: test.com\r\n\r\n" \
          "GET /second HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"
        )
        first = socket.read_response
        second = socket.read_response

        assert_equal "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nhello", first.raw, "failed for #{path}"
        assert_equal(
          "HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-length: 6\r\n\r\nsecond",
          second.raw,
          "failed for #{path}"
        )
      end
    end
  end

  def test_body_shorter_than_content_length_closes_connection_and_skips_pipelined_request
    config = <<~RUBY
      date_header false
      calls = 0
      app do |env|
        calls += 1
        case env["PATH_INFO"]
        when "/short-array"
          [200, { "X-Calls" => calls.to_s, "Content-Length" => "10" }, ["hello"]]
        when "/short-empty"
          [200, { "X-Calls" => calls.to_s, "Content-Length" => "10" }, []]
        when "/short-enum"
          [200, { "X-Calls" => calls.to_s, "Content-Length" => "10" }, ["hello"].to_enum]
        when "/second"
          [200, {}, ["should-not-run"]]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      {
        "/short-array" => "hello",
        "/short-empty" => "",
        "/short-enum" => "hello"
      }.each_with_index do |(path, expected_body), idx|
        socket = server.connect
        socket.write(
          "GET #{path} HTTP/1.1\r\nHost: test.com\r\n\r\n" \
          "GET /second HTTP/1.1\r\nHost: test.com\r\n\r\n"
        )
        raw = socket.read_until_eof
        expected =
          "HTTP/1.1 200 OK\r\nx-calls: #{idx + 1}\r\ncontent-length: 10\r\n\r\n#{expected_body}"

        assert_equal expected, raw, "failed for #{path}"
      end
    end
  end

  def test_long_body_reports_to_lowlevel_error_handler
    config = <<~RUBY
      date_header false
      lowlevel_error_handler do |err, env|
        warn "LOWLEVEL_REPORT: \#{env["PATH_INFO"]} | \#{err.message}"
        [500, {}, ["error"]]
      end
      app do |_env|
        [200, { "X-Header" => "Works", "Content-Length" => "5" }, ["helloworld"]]
      end
    RUBY

    with_puma_server(config: config) do |server|
      response = server.request(CLOSE_REQUEST)

      assert_equal(
        "HTTP/1.1 200 OK\r\nx-header: Works\r\nconnection: close\r\ncontent-length: 5\r\n\r\nhello",
        response.raw
      )
      line = server.wait_for_stderr("LOWLEVEL_REPORT:")
      assert_includes line, "/ | "
      assert_match(/exceeded declared Content-Length \(5 bytes\)/, line)
    end
  end
end
