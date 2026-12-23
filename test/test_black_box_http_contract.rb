# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"
require "digest"
require "json"
require "base64"

# Layer 1 & Layer 2 black-box end-to-end HTTP <-> Rack contract suite.
#
# Validates wire HTTP/1.0 & HTTP/1.1 request parsing, Rack `env` fidelity,
# body framing (fixed and chunked, small and tempfile-spilled), response body
# shapes, 100-continue, 103 Early Hints, PROXY protocol v1, set_remote_address,
# lowlevel_error_handler, and single-vs-cluster differential parity strictly
# across the `bin/puma` process boundary.
class TestBlackBoxHttpContract < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  ENV_ECHO_CONFIG = <<~'RUBY'
    require "json"
    require "digest"
    require "base64"
    date_header false
    app do |env|
      input = env["rack.input"] ? env["rack.input"].read : ""
      keys = %w[
        REQUEST_METHOD PATH_INFO SCRIPT_NAME QUERY_STRING REQUEST_URI
        SERVER_PROTOCOL SERVER_NAME SERVER_PORT REMOTE_ADDR
        rack.url_scheme CONTENT_TYPE CONTENT_LENGTH
      ]
      snapshot = {}
      keys.each { |k| snapshot[k] = env[k] if env.key?(k) }
      env.each do |k, v|
        snapshot[k] = v if k.start_with?("HTTP_")
      end
      snapshot["body_bytesize"] = input.bytesize
      snapshot["body_sha256"] = Digest::SHA256.hexdigest(input)
      snapshot["body_b64"] = input.bytesize <= 256 ? Base64.strict_encode64(input) : nil
      [200, { "content-type" => "application/json" }, [JSON.generate(snapshot)]]
    end
  RUBY

  def test_rack_env_request_line_headers_host_and_forwarded_scheme
    with_puma_server(config: ENV_ECHO_CONFIG) do |server|
      # Standard origin-form request with query, whitespace trimming, HTAB, and empty header
      req =
        "GET /items/42;v=2?a=1&b=%20two HTTP/1.1\r\n" \
        "Host: example.com:8080\r\n" \
        "Content-Type: application/json\r\n" \
        "X-Strip-Me: \t Strip This \t   \r\n" \
        "X-Tab: Left\tRight\r\n" \
        "X-Empty:\r\n" \
        "Connection: close\r\n\r\n"
      env = JSON.parse(server.request(req).body)

      assert_equal "GET", env["REQUEST_METHOD"]
      assert_equal "/items/42;v=2", env["PATH_INFO"]
      assert_equal "", env["SCRIPT_NAME"]
      assert_equal "a=1&b=%20two", env["QUERY_STRING"]
      assert_equal "/items/42;v=2?a=1&b=%20two", env["REQUEST_URI"]
      assert_equal "HTTP/1.1", env["SERVER_PROTOCOL"]
      assert_equal "example.com", env["SERVER_NAME"]
      assert_equal "8080", env["SERVER_PORT"]
      assert_equal "127.0.0.1", env["REMOTE_ADDR"]
      assert_equal "http", env["rack.url_scheme"]
      assert_equal "application/json", env["CONTENT_TYPE"]
      assert_nil env["HTTP_CONTENT_TYPE"]
      assert_equal "Strip This", env["HTTP_X_STRIP_ME"]
      assert_equal "Left\tRight", env["HTTP_X_TAB"]
      assert_equal "", env["HTTP_X_EMPTY"]

      # IPv6 Host header with port
      ipv6_env = JSON.parse(
        server.request("GET / HTTP/1.1\r\nHost: [::1]:9292\r\nConnection: close\r\n\r\n").body
      )
      assert_equal "[::1]", ipv6_env["SERVER_NAME"]
      assert_equal "9292", ipv6_env["SERVER_PORT"]

      # Headers named like request-line Rack keys are HTTP_-prefixed and never overwrite request-line keys
      spoof_req =
        "GET /real?k=v HTTP/1.1\r\nHost: example.com\r\n" \
        "Query-String: spoof\r\nRequest-Path: /spoof\r\nRequest-Uri: /spoof\r\n" \
        "Request-Method: DELETE\r\nServer-Protocol: HTTP/9.9\r\nConnection: close\r\n\r\n"
      spoof_env = JSON.parse(server.request(spoof_req).body)
      assert_equal "GET", spoof_env["REQUEST_METHOD"]
      assert_equal "/real", spoof_env["PATH_INFO"]
      assert_equal "k=v", spoof_env["QUERY_STRING"]
      assert_equal "HTTP/1.1", spoof_env["SERVER_PROTOCOL"]
      assert_equal "spoof", spoof_env["HTTP_QUERY_STRING"]
      assert_equal "/spoof", spoof_env["HTTP_REQUEST_PATH"]

      # Forwarded scheme headers set rack.url_scheme to https
      [
        "X-Forwarded-Proto: https\r\n",
        "X-Forwarded-Ssl: on\r\n",
        "X-Forwarded-Scheme: https\r\n"
      ].each do |header|
        forwarded_env = JSON.parse(
          server.request("GET / HTTP/1.1\r\nHost: example.com\r\n#{header}Connection: close\r\n\r\n").body
        )
        assert_equal "https", forwarded_env["rack.url_scheme"], "Expected https for #{header.inspect}"
      end
    end
  end

  def test_absolute_form_request_targets
    with_puma_server(config: ENV_ECHO_CONFIG) do |server|
      # Absolute-form URI overrides Host header and preserves PATH_INFO and QUERY_STRING
      abs_env = JSON.parse(
        server.request(
          "GET http://override.example:8080/api/v1?x=1 HTTP/1.1\r\nHost: ignored.example\r\nConnection: close\r\n\r\n"
        ).body
      )
      assert_equal "override.example", abs_env["SERVER_NAME"]
      assert_equal "8080", abs_env["SERVER_PORT"]
      assert_equal "/api/v1", abs_env["PATH_INFO"]
      assert_equal "x=1", abs_env["QUERY_STRING"]

      # Absolute-form URI with empty path defaults PATH_INFO to "/"
      empty_path_env = JSON.parse(
        server.request(
          "GET http://override.example?only=query HTTP/1.1\r\nHost: override.example\r\nConnection: close\r\n\r\n"
        ).body
      )
      assert_equal "/", empty_path_env["PATH_INFO"]
      assert_equal "only=query", empty_path_env["QUERY_STRING"]

      # Hierarchical non-http scheme is delivered cleanly
      custom_scheme_env = JSON.parse(
        server.request(
          "GET custom://service.internal:7000/resource?k=v HTTP/1.1\r\nHost: ignored\r\nConnection: close\r\n\r\n"
        ).body
      )
      assert_equal "/resource", custom_scheme_env["PATH_INFO"]
      assert_equal "k=v", custom_scheme_env["QUERY_STRING"]
    end
  end

  def test_allow_underscore_headers_configuration
    allowed_config = <<~'RUBY'
      require "json"
      date_header false
      allow_underscore_headers true
      app do |env|
        [200, {}, [JSON.generate("x_foo" => env["HTTP_X_FOO"], "ct" => env["CONTENT_TYPE"])]]
      end
    RUBY

    with_puma_server(config: allowed_config) do |server|
      data = JSON.parse(
        server.request(
          "GET / HTTP/1.1\r\nHost: test.com\r\nX_Foo: bar\r\nContent_Type: text/plain\r\nConnection: close\r\n\r\n"
        ).body
      )
      assert_equal "bar", data["x_foo"]
      assert_nil data["ct"], "Underscore Content_Type must not populate CONTENT_TYPE"
    end

    disallowed_config = <<~'RUBY'
      require "json"
      date_header false
      allow_underscore_headers false
      app do |env|
        [200, {}, [JSON.generate("x_foo" => env["HTTP_X_FOO"], "x_dash" => env["HTTP_X_DASH"])]]
      end
    RUBY

    with_puma_server(config: disallowed_config) do |server|
      data = JSON.parse(
        server.request(
          "GET / HTTP/1.1\r\nHost: test.com\r\nX_Foo: dropped\r\nX-Dash: kept\r\nConnection: close\r\n\r\n"
        ).body
      )
      assert_nil data["x_foo"]
      assert_equal "kept", data["x_dash"]
    end
  end

  def test_fixed_and_chunked_request_bodies_crossing_chunk_and_tempfile_thresholds
    with_puma_server(config: ENV_ECHO_CONFIG) do |server|
      # Fixed Content-Length: small, 32 KiB (> CHUNK_SIZE 16 KiB), and 200 KiB (> MAX_BODY 112 KiB tempfile spillover)
      [13, 32 * 1024 + 137, 200 * 1024 + 313].each do |size|
        payload = Random.new(size).bytes(size)
        req =
          "POST /upload HTTP/1.1\r\nHost: test.com\r\n" \
          "Content-Length: #{size}\r\nConnection: close\r\n\r\n".b + payload
        env = JSON.parse(server.request(req).body)

        assert_equal size, env["body_bytesize"], "size mismatch for fixed #{size}"
        assert_equal Digest::SHA256.hexdigest(payload), env["body_sha256"], "sha256 mismatch for fixed #{size}"
        assert_equal size.to_s, env["CONTENT_LENGTH"]
      end

      # Large chunked upload (> 150 KiB) with mixed-case header, leading-zero hex sizes, and UTF-8 bytes
      chunked_payload = Random.new(99).bytes(150 * 1024 + 91)
      socket = server.connect
      socket.write("POST /chunked HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: ChUnKeD\r\nConnection: close\r\n\r\n")
      offset = 0
      chunk_index = 0
      while offset < chunked_payload.bytesize
        part = chunked_payload.byteslice(offset, 4_097)
        offset += part.bytesize
        hex_size = chunk_index.zero? ? "000#{part.bytesize.to_s(16)}" : part.bytesize.to_s(16)
        chunk_index += 1
        socket.write("#{hex_size}\r\n#{part}\r\n")
      end
      socket.write("0\r\n\r\n")

      env = JSON.parse(socket.read_response(timeout: 10).body)
      assert_equal chunked_payload.bytesize, env["body_bytesize"]
      assert_equal Digest::SHA256.hexdigest(chunked_payload), env["body_sha256"]
      assert_equal chunked_payload.bytesize.to_s, env["CONTENT_LENGTH"]
    end
  end

  def test_chunked_request_split_across_every_framing_boundary_and_keep_alive
    with_puma_server(config: ENV_ECHO_CONFIG) do |server|
      # Fragmented writes across chunk size hex, chunk CRLFs, data bytes, and final CRLF
      fragments = [
        "POST /split HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n\r\n",
        "0", "b", "\r", "\n",
        "hello", " world", "\r", "\n",
        "5\r\n", "again", "\r", "\n",
        "0", "\r", "\n", "\r", "\n"
      ]

      socket = server.connect
      fragments.each do |fragment|
        socket.write(fragment)
        sleep 0.005
      end

      first = JSON.parse(socket.read_response.body)
      assert_equal "hello worldagain", Base64.strict_decode64(first["body_b64"])
      assert_equal "16", first["CONTENT_LENGTH"]

      # Back-to-back chunked requests on the same persistent connection
      5.times do |idx|
        text = "chunk-keepalive-#{idx}"
        conn_hdr = idx == 4 ? "Connection: close\r\n" : ""
        socket.write(
          "POST /ka-#{idx} HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n#{conn_hdr}\r\n" \
          "#{text.bytesize.to_s(16)}\r\n#{text}\r\n0\r\n\r\n"
        )
        env = JSON.parse(socket.read_response.body)
        assert_equal "/ka-#{idx}", env["PATH_INFO"]
        assert_equal text, Base64.strict_decode64(env["body_b64"])
      end
    end
  end

  def test_request_body_wait_tracks_trickled_fixed_and_chunked_uploads
    config = <<~'RUBY'
      date_header false
      app do |env|
        body = env["rack.input"].read
        wait_ms = env["puma.request_body_wait"]
        [200, {}, ["#{body}|#{wait_ms}"]]
      end
    RUBY

    with_puma_server(config: config) do |server|
      # Trickled Content-Length body
      fixed_socket = server.connect
      fixed_socket.write("POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length: 10\r\nConnection: close\r\n\r\nhello")
      sleep 0.15
      fixed_socket.write("world")
      fixed_body, fixed_wait = fixed_socket.read_response.body.split("|", 2)
      assert_equal "helloworld", fixed_body
      assert_operator fixed_wait.to_i, :>=, 100

      # Trickled chunked body
      chunk_socket = server.connect
      chunk_socket.write("POST / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n")
      sleep 0.15
      chunk_socket.write("5\r\nworld\r\n0\r\n\r\n")
      chunk_body, chunk_wait = chunk_socket.read_response.body.split("|", 2)
      assert_equal "helloworld", chunk_body
      assert_operator chunk_wait.to_i, :>=, 100
    end
  end

  def test_response_body_types_file_to_path_pipe_stringio_large_and_half_closed_client
    file_payload = Random.new(77).bytes(128 * 1024 + 19)
    large_payload = Random.new(88).bytes(1024 * 1024 + 37)

    Tempfile.create(%w[puma_body .bin]) do |tmp|
      tmp.binmode
      tmp.write(file_payload)
      tmp.flush

      config = <<~RUBY
        require "stringio"
        date_header false
        FILE_PATH = #{tmp.path.inspect}
        LARGE_SIZE = #{large_payload.bytesize}
        LARGE_BODY = Random.new(88).bytes(LARGE_SIZE)

        class ToPathBody
          def initialize(path)
            @path = path
          end

          def to_path
            @path
          end

          def each
            File.open(@path, "rb") do |f|
              while (chunk = f.read(16_384))
                yield chunk
              end
            end
          end
        end

        app do |env|
          case env["PATH_INFO"]
          when "/file"
            [200, { "content-type" => "application/octet-stream" }, File.open(FILE_PATH, "rb")]
          when "/to-path"
            [200, { "content-type" => "application/octet-stream" }, ToPathBody.new(FILE_PATH)]
          when "/stringio"
            [200, { "content-type" => "text/plain" }, StringIO.new("from-stringio")]
          when "/pipe"
            r, w = IO.pipe
            Thread.new do
              w.write("pipe-part-1;")
              w.write("pipe-part-2")
              w.close
            end
            [200, { "content-type" => "text/plain" }, r]
          when "/large"
            [200, { "content-type" => "application/octet-stream" }, [LARGE_BODY]]
          when "/half-close"
            [200, { "content-type" => "text/plain" }, ["still-delivered"]]
          end
        end
      RUBY

      with_puma_server(config: config) do |server|
        file_resp = server.request("GET /file HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal file_payload.bytesize.to_s, file_resp.header("content-length")
        assert_equal Digest::SHA256.hexdigest(file_payload), Digest::SHA256.hexdigest(file_resp.body)

        to_path_resp = server.request("GET /to-path HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal Digest::SHA256.hexdigest(file_payload), Digest::SHA256.hexdigest(to_path_resp.body)

        sio_resp = server.request("GET /stringio HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal "from-stringio", sio_resp.decoded_body

        pipe11 = server.request("GET /pipe HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal "chunked", pipe11.header("transfer-encoding")
        assert_equal "pipe-part-1;pipe-part-2", pipe11.decoded_body

        pipe10 = server.request("GET /pipe HTTP/1.0\r\n\r\n")
        assert_nil pipe10.header("transfer-encoding")
        assert_equal "pipe-part-1;pipe-part-2", pipe10.body

        large_resp = server.request("GET /large HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal large_payload.bytesize.to_s, large_resp.header("content-length")
        assert_equal Digest::SHA256.hexdigest(large_payload), Digest::SHA256.hexdigest(large_resp.body)

        # Client half-closes TCP write side immediately after sending request; server still delivers full response.
        half_socket = server.connect
        half_socket.write("GET /half-close HTTP/1.1\r\nHost: test.com\r\n\r\n")
        half_socket.close_write
        half_resp = half_socket.read_response
        assert_equal 200, half_resp.status
        assert_equal "still-delivered", half_resp.body
      end
    end
  end

  def test_expect_100_continue_and_continue_callback_contract
    config = <<~'RUBY'
      $stdout.sync = true
      require "json"
      require "rack/body_proxy"
      date_header false
      http_content_length_limit 50

      continue_callback do |env|
        $stdout.puts("CALLBACK_PATH:#{env["PATH_INFO"]}")
        case env["PATH_INFO"]
        when "/inspect"
          snapshot = {
            "PATH_INFO" => env["PATH_INFO"],
            "QUERY_STRING" => env["QUERY_STRING"],
            "SERVER_NAME" => env["SERVER_NAME"],
            "SERVER_PORT" => env["SERVER_PORT"],
            "rack.url_scheme" => env["rack.url_scheme"],
            "REMOTE_ADDR" => env["REMOTE_ADDR"],
            "HTTP_X_CUSTOM" => env["HTTP_X_CUSTOM"]
          }
          $stdout.puts("CALLBACK_ENV:#{JSON.generate(snapshot)}")
          false
        when "/reject"
          body = Rack::BodyProxy.new(["too big"]) { $stdout.puts("CALLBACK_BODY_CLOSED") }
          [417, { "content-type" => "text/plain" }, body]
        when "/redirect"
          [307, { "location" => "https://uploads.example.com/" }, []]
        when "/boom"
          raise "callback blew up"
        else
          false
        end
      end

      app do |env|
        $stdout.puts("APP_CALLED:#{env["PATH_INFO"]}")
        body = env["rack.input"] ? env["rack.input"].read : ""
        [200, { "content-type" => "text/plain" }, [body]]
      end
    RUBY

    with_puma_server(config: config) do |server|
      # RFC 9110 Expect variants send 100 Continue, then receive body and return 200
      [
        "Expect: 100-Continue",
        "Expect: 100-CONTINUE",
        "Expect: 100-continue\r\nExpect: 100-continue",
        "Expect: , 100-continue"
      ].each do |expect_hdr|
        socket = server.connect
        socket.write(
          "POST /ok HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n" \
          "Content-Length: 5\r\n#{expect_hdr}\r\n\r\n"
        )
        interim = socket.read_response
        assert_equal "HTTP/1.1 100 Continue", interim.status_line, "Failed for #{expect_hdr.inspect}"

        socket.write("hello")
        final = socket.read_response
        assert_equal 200, final.status
        assert_equal "hello", final.body
      end

      # Normalized env passed to continue_callback before body arrives
      inspect_socket = server.connect
      inspect_socket.write(
        "POST http://example.com:8080/inspect?a=1 HTTP/1.1\r\nHost: test.com\r\n" \
        "X_Custom: value\r\nExpect: 100-continue\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello"
      )
      assert_equal 100, inspect_socket.read_response.status
      assert_equal "hello", inspect_socket.read_response.body
      env_line = server.wait_for_stdout("CALLBACK_ENV:", timeout: 5)
      cb_env = JSON.parse(env_line.sub("CALLBACK_ENV:", ""))
      assert_equal "/inspect", cb_env["PATH_INFO"]
      assert_equal "a=1", cb_env["QUERY_STRING"]
      assert_equal "example.com", cb_env["SERVER_NAME"]
      assert_equal "8080", cb_env["SERVER_PORT"]
      assert_equal "http", cb_env["rack.url_scheme"]
      assert_equal "127.0.0.1", cb_env["REMOTE_ADDR"]
      assert_equal "value", cb_env["HTTP_X_CUSTOM"]

      # Content-Length exceeding http_content_length_limit returns 413 WITHOUT sending 100 Continue or calling callback
      over_limit = server.request(
        "POST /over-limit HTTP/1.1\r\nHost: test.com\r\nContent-Length: 51\r\nExpect: 100-continue\r\n\r\n"
      )
      assert_equal 413, over_limit.status
      refute_includes server.stdout, "CALLBACK_PATH:/over-limit"

      # Callback rejection skips body & app and closes returned body
      reject_resp = server.request(
        "POST /reject HTTP/1.1\r\nHost: test.com\r\nContent-Length: 10\r\nExpect: 100-continue\r\n\r\n"
      )
      assert_equal 417, reject_resp.status
      assert_equal "too big", reject_resp.body
      assert server.wait_for_stdout("CALLBACK_BODY_CLOSED", timeout: 5)
      refute_includes server.stdout, "APP_CALLED:/reject"

      # Callback 307 redirect skips body & app and closes connection
      redir_resp = server.request(
        "POST /redirect HTTP/1.1\r\nHost: test.com\r\nContent-Length: 10\r\nExpect: 100-continue\r\n\r\n"
      )
      assert_equal 307, redir_resp.status
      assert_equal "https://uploads.example.com/", redir_resp.header("location")
      assert_equal "close", redir_resp.header("connection")
      refute_includes server.stdout, "APP_CALLED:/redirect"

      # Callback raising returns 500 without 100 Continue
      boom_resp = server.request(
        "POST /boom HTTP/1.1\r\nHost: test.com\r\nContent-Length: 10\r\nExpect: 100-continue\r\n\r\n"
      )
      assert_equal 500, boom_resp.status

      # Non-matching Expect and missing Expect do not invoke callback or send 100 Continue
      no_expect = server.request("GET /no-expect HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, no_expect.status
      refute_includes server.stdout, "CALLBACK_PATH:/no-expect"

      other_expect = server.request(
        "GET /other-expect HTTP/1.1\r\nHost: test.com\r\nExpect: other\r\nConnection: close\r\n\r\n"
      )
      assert_equal 200, other_expect.status
      refute_includes server.stdout, "CALLBACK_PATH:/other-expect"
    end
  end

  def test_early_hints_multiple_103_off_by_default_and_omitted_on_http10
    # Off by default: env["rack.early_hints"] is nil
    default_config = <<~'RUBY'
      date_header false
      app { |env| [200, {}, [env["rack.early_hints"].nil?.to_s]] }
    RUBY

    with_puma_server(config: default_config) do |server|
      resp = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "true", resp.body
    end

    # Enabled: multiple 103 responses with array values precede 200, do not leak headers, and are skipped on HTTP/1.0
    enabled_config = <<~'RUBY'
      date_header false
      early_hints true
      app do |env|
        env["rack.early_hints"].call("Link" => ["</a.css>; rel=preload", "</b.js>; rel=preload"])
        env["rack.early_hints"].call("Link" => "</c.png>; rel=preload")
        [200, { "x-final" => "yes" }, ["final body"]]
      end
    RUBY

    with_puma_server(config: enabled_config) do |server|
      socket = server.connect
      socket.write("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")

      hint1 = socket.read_response
      hint2 = socket.read_response
      final = socket.read_response

      assert_equal 103, hint1.status
      assert_equal ["</a.css>; rel=preload", "</b.js>; rel=preload"], hint1.header_values("link")
      assert_lowercase_wire_headers hint1

      assert_equal 103, hint2.status
      assert_equal ["</c.png>; rel=preload"], hint2.header_values("link")
      assert_lowercase_wire_headers hint2

      assert_equal 200, final.status
      assert_equal "yes", final.header("x-final")
      assert_empty final.header_values("link"), "Early hint headers must not leak onto final response"
      assert_equal "final body", final.body

      # HTTP/1.0 never receives 103 Early Hints
      http10_resp = server.request("GET / HTTP/1.0\r\n\r\n")
      assert_equal 200, http10_resp.status
      assert_equal "final body", http10_resp.body
    end
  end

  def test_proxy_protocol_v1_and_set_remote_address_over_tcp
    proxy_config = <<~'RUBY'
      date_header false
      set_remote_address proxy_protocol: :v1
      supported_http_methods :any
      app do |env|
        body = env["rack.input"] ? env["rack.input"].read : ""
        [200, {}, ["#{env["REMOTE_ADDR"]}|#{body}"]]
      end
    RUBY

    with_puma_server(config: proxy_config) do |server|
      # TCP4 and TCP6
      tcp4 = server.request("PROXY TCP4 1.2.3.4 5.6.7.8 10000 80\r\nGET / HTTP/1.0\r\n\r\n")
      assert_equal "1.2.3.4|", tcp4.body

      tcp6 = server.request("PROXY TCP6 fd00::1 fd00::2 10000 80\r\nGET / HTTP/1.0\r\n\r\n")
      assert_equal "fd00::1|", tcp6.body

      # PROXY UNKNOWN (bare, with trailing tokens, and up to 107 bytes) falls back to socket peer
      [
        "PROXY UNKNOWN\r\nGET / HTTP/1.0\r\n\r\n",
        "PROXY UNKNOWN 1.2.3.4 5.6.7.8 10000 80\r\nGET / HTTP/1.0\r\n\r\n",
        "PROXY UNKNOWN #{'x' * (107 - 'PROXY UNKNOWN '.bytesize - 2)}\r\nGET / HTTP/1.0\r\n\r\n"
      ].each do |raw|
        resp = server.request(raw)
        assert_equal 200, resp.status
        assert_equal "127.0.0.1|", resp.body
      end

      # Malformed PROXY UNKNOWN token rejected
      bad_unknown = server.request("PROXY UNKNOWNfoo\r\nGET / HTTP/1.0\r\n\r\n")
      assert_equal 400, bad_unknown.status

      # PROXY line without CRLF at max length closes connection
      no_crlf_socket = server.connect
      no_crlf_socket.write("PROXY #{'A' * (107 - 'PROXY '.bytesize)}")
      assert no_crlf_socket.closed_by_peer?(timeout: 3)

      # Non-PROXY request over 107 bytes still works
      long_non_proxy = server.request("GET /#{'a' * 110} HTTP/1.0\r\n\r\n")
      assert_equal 200, long_non_proxy.status

      # Embedded PROXY line in POST body is preserved as body, not parsed as PROXY protocol
      embedded = "prefix\nPROXY TCP4 1.1.1.1 2.2.2.2 3 4\r\nsuffix"
      post_resp = server.request(
        "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length: #{embedded.bytesize}\r\nConnection: close\r\n\r\n#{embedded}"
      )
      assert_equal "127.0.0.1|#{embedded}", post_resp.body

      # Second PROXY header on keep-alive connection is rejected, while PROXY HTTP method is allowed
      ka_reject_socket = server.connect
      ka_reject_socket.write("PROXY TCP4 1.2.3.4 5.6.7.8 10000 80\r\nGET /one HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal "1.2.3.4|", ka_reject_socket.read_response.body
      ka_reject_socket.write("PROXY TCP4 9.9.9.9 5.6.7.8 10000 80\r\nGET /two HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal 400, ka_reject_socket.read_response.status

      ka_method_socket = server.connect
      ka_method_socket.write("PROXY TCP4 1.2.3.4 5.6.7.8 10000 80\r\nGET /one HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal "1.2.3.4|", ka_method_socket.read_response.body
      ka_method_socket.write("PROXY /two HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      second = ka_method_socket.read_response
      assert_equal 200, second.status
      assert_equal "1.2.3.4|", second.body
    end

    # set_remote_address header:
    header_config = <<~'RUBY'
      date_header false
      set_remote_address header: "X-Client-IP"
      app { |env| [200, {}, [env["REMOTE_ADDR"]]] }
    RUBY

    with_puma_server(config: header_config) do |server|
      with_hdr = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nX-Client-IP: 203.0.113.5\r\nConnection: close\r\n\r\n")
      assert_equal "203.0.113.5", with_hdr.body

      without_hdr = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "127.0.0.1", without_hdr.body
    end
  end

  def test_lowlevel_error_handler_receives_error_env_status_and_closes_bodies
    config = <<~'RUBY'
      $stdout.sync = true
      require "rack/body_proxy"
      date_header false

      class ::NoBacktraceError < StandardError
        def backtrace
          nil
        end

        def message
          "no backtrace error"
        end
      end

      lowlevel_error_handler do |err, env, status|
        body = Rack::BodyProxy.new(["handled:#{err.class}:#{env["PATH_INFO"]}:#{status}"]) do
          $stdout.puts("ERROR_BODY_CLOSED")
        end
        [502, { "content-type" => "text/plain" }, body]
      end

      app do |env|
        case env["PATH_INFO"]
        when "/raise"
          raise "app exploded"
        when "/no-backtrace"
          raise ::NoBacktraceError
        when "/bad-status"
          app_body = Rack::BodyProxy.new(["never-sent"]) { $stdout.puts("APP_BODY_CLOSED") }
          [[0, 1], {}, app_body]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      r1 = server.request("GET /raise HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 502, r1.status
      assert_equal "handled:RuntimeError:/raise:500", r1.body
      assert server.wait_for_stdout("ERROR_BODY_CLOSED", timeout: 5)

      r2 = server.request("GET /no-backtrace HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 502, r2.status
      assert_equal "handled:NoBacktraceError:/no-backtrace:500", r2.body

      r3 = server.request("GET /bad-status HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 502, r3.status
      refute_includes r3.body, "never-sent"
      assert server.wait_for_stdout("APP_BODY_CLOSED", timeout: 5)
    end
  end

  def test_differential_parity_between_single_mode_and_cluster_mode
    skip_unless :fork

    scenarios = [
      "GET /hello?a=1&b=two HTTP/1.1\r\nHost: diff.example:8080\r\nX-Custom: val\r\nConnection: close\r\n\r\n",
      "GET http://override.example/abs?q=%27%%27 HTTP/1.1\r\nHost: ignored\r\nConnection: close\r\n\r\n",
      "POST /fixed HTTP/1.1\r\nHost: diff.example\r\nContent-Type: text/plain\r\nContent-Length: 11\r\nConnection: close\r\n\r\nhello world",
      "POST /chunked HTTP/1.1\r\nHost: diff.example\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
      "GET /missing-host HTTP/1.1\r\n\r\n",
      "POST /smuggle HTTP/1.1\r\nHost: diff.example\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
    ]

    with_puma_server(workers: 0, environment: "production", config: ENV_ECHO_CONFIG) do |single|
      with_puma_server(workers: 2, threads: "1:2", environment: "production", config: ENV_ECHO_CONFIG) do |cluster|
        scenarios.each do |raw_request|
          single_resp = single.request(raw_request)
          cluster_resp = cluster.request(raw_request)

          assert_equal single_resp.status_line, cluster_resp.status_line,
            "Status line diverged for #{raw_request.lines.first.inspect}"
          assert_equal single_resp.headers, cluster_resp.headers,
            "Headers diverged for #{raw_request.lines.first.inspect}"
          if single_resp.status == 200
            assert_equal JSON.parse(single_resp.body), JSON.parse(cluster_resp.body),
              "Rack env diverged for #{raw_request.lines.first.inspect}"
          end
        end

        # Pipelined requests produce identical wire responses in both modes
        pipelined =
          "GET /p1 HTTP/1.1\r\nHost: diff.example\r\n\r\n" \
          "GET /p2 HTTP/1.1\r\nHost: diff.example\r\nConnection: close\r\n\r\n"

        s_sock = single.connect
        s_sock.write(pipelined)
        s_pair = [s_sock.read_response.raw, s_sock.read_response.raw]

        c_sock = cluster.connect
        c_sock.write(pipelined)
        c_pair = [c_sock.read_response.raw, c_sock.read_response.raw]

        assert_equal s_pair, c_pair
      end
    end
  end

  def test_jruby_http11_max_length_env_vars
    skip_unless :jruby

    envs = %w[
      PUMA_REQUEST_URI_MAX_LENGTH
      PUMA_REQUEST_PATH_MAX_LENGTH
      PUMA_QUERY_STRING_MAX_LENGTH
    ]
    default_exp = [1024 * 12, 8192, 10 * 1024]
    cases = [
      { envs: %w[60000 61000 62000], exp: [60_000, 61_000, 62_000], error_indexes: [] },
      { envs: ["", "abc", nil], exp: default_exp, error_indexes: [1] },
      { envs: %w[-4000 0 3000.45], exp: default_exp, error_indexes: [0, 1, 2] }
    ]

    config = <<~'RUBY'
      require "json"
      app do |_env|
        [200, { "content-type" => "application/json" }, [JSON.generate({
          MAX_REQUEST_URI_LENGTH:      org.jruby.puma.Http11::MAX_REQUEST_URI_LENGTH,
          MAX_REQUEST_PATH_LENGTH:     org.jruby.puma.Http11::MAX_REQUEST_PATH_LENGTH,
          MAX_QUERY_STRING_LENGTH:     org.jruby.puma.Http11::MAX_QUERY_STRING_LENGTH,
          MAX_REQUEST_URI_LENGTH_ERR:  org.jruby.puma.Http11::MAX_REQUEST_URI_LENGTH_ERR,
          MAX_REQUEST_PATH_LENGTH_ERR: org.jruby.puma.Http11::MAX_REQUEST_PATH_LENGTH_ERR,
          MAX_QUERY_STRING_LENGTH_ERR: org.jruby.puma.Http11::MAX_QUERY_STRING_LENGTH_ERR
        })]]
      end
    RUBY

    cases.each do |conf|
      env = { envs[0] => conf[:envs][0], envs[1] => conf[:envs][1], envs[2] => conf[:envs][2] }
      with_puma_server(config: config, env: env) do |server|
        response = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal 200, response.status
        result = JSON.parse(response.body)

        assert_equal conf[:exp][0], result["MAX_REQUEST_URI_LENGTH"]
        assert_equal conf[:exp][1], result["MAX_REQUEST_PATH_LENGTH"]
        assert_equal conf[:exp][2], result["MAX_QUERY_STRING_LENGTH"]

        assert_includes result["MAX_REQUEST_URI_LENGTH_ERR"], "longer than the #{conf[:exp][0]} allowed length"
        assert_includes result["MAX_REQUEST_PATH_LENGTH_ERR"], "longer than the #{conf[:exp][1]} allowed length"
        assert_includes result["MAX_QUERY_STRING_LENGTH_ERR"], "longer than the #{conf[:exp][2]} allowed length"

        conf[:error_indexes].each do |index|
          expected = "The value #{conf[:envs][index]} for #{envs[index]} is invalid. " \
            "Using default value #{default_exp[index]} instead"
          assert_includes server.stderr, expected
        end
      end
    end
  end
end
