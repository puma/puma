# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"

# Black-box end-to-end tests for Rack full hijack (`env["rack.hijack"]`) and
# partial hijack (`body.call(io)` and `headers["rack.hijack"]`), across both
# single mode and cluster mode.
class TestPumaServerHijack < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  GET_11 = "GET / HTTP/1.1\r\nHost: test.com\r\n\r\n"

  def test_full_hijack_bidirectional_echo_and_body_close
    config = <<~'RUBY'
      $stdout.sync = true
      require "rack/body_proxy"
      date_header false
      app do |env|
        io = env["rack.hijack"].call
        io.write("Server listening")
        io.flush
        2.times do
          io.to_io.wait_readable(5)
          msg = io.readpartial(256)
          io.write("echo:#{msg}")
          io.flush
        end
        io.close
        body = Rack::BodyProxy.new([]) { $stdout.puts("HIJACK_BODY_CLOSED") }
        [200, {}, body]
      end
    RUBY

    with_puma_server(config: config) do |server|
      stderr_before = server.stderr_line_count
      socket = server.connect
      socket.write(GET_11)

      assert_equal "Server listening", socket.read_some(256, timeout: 5)

      socket.write("frame-one")
      assert_equal "echo:frame-one", socket.read_some(256, timeout: 5)

      socket.write("frame-two")
      assert_equal "echo:frame-two", socket.read_some(256, timeout: 5)

      assert socket.closed_by_peer?(timeout: 5), "Server close must propagate to hijacked client"
      assert server.wait_for_stdout("HIJACK_BODY_CLOSED", timeout: 5)
      assert_empty server.stderr_since(stderr_before)
    end
  end

  def test_full_hijack_client_close_propagates_to_app
    config = <<~'RUBY'
      $stdout.sync = true
      date_header false
      app do |env|
        io = env["rack.hijack"].call
        io.write("ready")
        io.flush
        io.to_io.wait_readable(5)
        data = io.readpartial(256)
        $stdout.puts("UNEXPECTED_DATA:#{data}")
        [200, {}, []]
      rescue EOFError, IOError, SystemCallError
        $stdout.puts("HIJACK_CLIENT_EOF")
        io&.close unless io&.closed?
        [200, {}, []]
      end
    RUBY

    with_puma_server(config: config, threads: "1:1") do |server|
      socket = server.connect
      socket.write(GET_11)
      assert_equal "ready", socket.read_some(256, timeout: 5)

      socket.close
      assert server.wait_for_stdout("HIJACK_CLIENT_EOF", timeout: 5)
    end
  end

  def test_full_hijack_exception_does_not_write_500_and_server_recovers
    config = <<~'RUBY'
      $stdout.sync = true
      date_header false
      lowlevel_error_handler do |err, _env|
        warn "LOWLEVEL_HIJACK_ERR:#{err.message}"
        [500, {}, ["LOWLEVEL"]]
      end
      app do |env|
        if env["PATH_INFO"] == "/hijack"
          env["rack.response_finished"] << lambda do |_e, status, headers, err|
            $stdout.puts("FINISHED:status=#{status.inspect}:headers=#{headers.inspect}:err=#{err&.message}")
          end
          hijacked_io = env["rack.hijack"].call
          hijacked_io.write("HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\nFROM-APP\n")
          hijacked_io.flush
          raise "error after hijack"
        else
          [200, {}, ["ok"]]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      socket = server.connect
      socket.write("GET /hijack HTTP/1.1\r\nHost: localhost\r\n\r\n")

      finished_line = server.wait_for_stdout("FINISHED:", timeout: 5)
      assert_equal "FINISHED:status=nil:headers=nil:err=error after hijack\n", finished_line

      response = socket.read_response(timeout: 5)
      assert_equal "FROM-APP\n", response.body
      assert_raises(Timeout::Error, EOFError) { socket.read_some(256, timeout: 0.2) }

      assert server.wait_for_stderr("LOWLEVEL_HIJACK_ERR:error after hijack", timeout: 5)

      # Server must continue serving subsequent requests normally.
      healthy = server.request("GET /ok HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      assert_equal 200, healthy.status
      assert_equal "ok", healthy.body
    end
  end

  def test_101_partial_hijack_via_callable_body
    config = <<~'RUBY'
      date_header false
      app do |_env|
        headers = {
          "Upgrade" => "websocket",
          "Connection" => "Upgrade",
          "Sec-WebSocket-Accept" => "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
          "Sec-WebSocket-Protocol" => "chat"
        }
        body = lambda do |io|
          io.to_io.wait_readable(5)
          io.write(io.readpartial(256))
          io.flush
          io.close
        end
        [101, headers, body]
      end
    RUBY

    with_puma_server(config: config) do |server|
      socket = server.connect
      socket.write(GET_11)

      response = socket.read_response(timeout: 5)
      assert_equal 101, response.status
      assert_equal "Upgrade", response.header("connection")
      assert_equal "websocket", response.header("upgrade")
      assert_lowercase_wire_headers response

      echo_msg = "This should echo..."
      socket.write(echo_msg)
      assert_equal echo_msg, socket.read_some(256, timeout: 5)
      assert socket.closed_by_peer?(timeout: 5)
    end
  end

  def test_101_partial_hijack_via_response_header
    config = <<~'RUBY'
      date_header false
      app do |_env|
        headers = {
          "Upgrade" => "websocket",
          "Connection" => "Upgrade",
          "Sec-WebSocket-Accept" => "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
          "Sec-WebSocket-Protocol" => "chat",
          "rack.hijack" => lambda do |io|
            io.to_io.wait_readable(5)
            io.write(io.readpartial(256))
            io.flush
            io.close
          end
        }
        [101, headers, []]
      end
    RUBY

    with_puma_server(config: config) do |server|
      socket = server.connect
      socket.write(GET_11)

      response = socket.read_response(timeout: 5)
      assert_equal 101, response.status
      assert_equal "Upgrade", response.header("connection")
      assert_nil response.header("rack.hijack")

      echo_msg = "This should echo..."
      socket.write(echo_msg)
      assert_equal echo_msg, socket.read_some(256, timeout: 5)
      assert socket.closed_by_peer?(timeout: 5)
    end
  end

  def test_http_10_partial_hijack_header_with_content_length
    config = <<~'RUBY'
      date_header false
      app do |_env|
        hijack_lambda = proc do |io|
          io.write("abc")
          io.write("de")
          io.close
        end
        [200, { "Content-Length" => "5", "rack.hijack" => hijack_lambda }, nil]
      end
    RUBY

    with_puma_server(config: config) do |server|
      response = server.request("GET / HTTP/1.0\r\nConnection: close\r\n\r\n")

      assert_equal "HTTP/1.0 200 OK\r\ncontent-length: 5\r\n\r\nabcde", response.raw
    end
  end

  def test_partial_hijack_closes_body_and_header_takes_precedence_over_callable_body
    config = <<~'RUBY'
      $stdout.sync = true
      require "rack/body_proxy"
      date_header false
      closed_count = 0
      app do |env|
        callable = ->(io) { io.write("from-body"); io.close }
        header_callable = ->(io) { io.write("from-header"); io.close }

        case env["PATH_INFO"]
        when "/body-only"
          body = Rack::BodyProxy.new(callable) { closed_count += 1; $stdout.puts("CLOSED:#{closed_count}") }
          [200, { "content-type" => "text/plain" }, body]
        when "/header-precedence"
          body = Rack::BodyProxy.new(callable) { closed_count += 1; $stdout.puts("CLOSED:#{closed_count}") }
          [200, { "content-type" => "text/plain", "rack.hijack" => header_callable }, body]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      body_resp = server.request("GET /body-only HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "from-body", body_resp.body
      assert server.wait_for_stdout("CLOSED:1", timeout: 5)

      header_resp = server.request("GET /header-precedence HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "from-header", header_resp.body
      assert server.wait_for_stdout("CLOSED:2", timeout: 5)
    end
  end

  def test_cluster_mode_full_and_partial_hijack
    skip_unless :fork

    config = <<~'RUBY'
      date_header false
      app do |env|
        case env["PATH_INFO"]
        when "/full"
          io = env["rack.hijack"].call
          io.write("worker:#{Process.pid}")
          io.flush
          io.to_io.wait_readable(5)
          msg = io.readpartial(256)
          io.write("ack:#{msg}")
          io.flush
          io.close
          [200, {}, []]
        when "/upgrade"
          headers = { "Upgrade" => "websocket", "Connection" => "Upgrade" }
          body = lambda do |io|
            io.to_io.wait_readable(5)
            io.write("ws:#{io.readpartial(256)}")
            io.flush
            io.close
          end
          [101, headers, body]
        end
      end
    RUBY

    with_puma_server(workers: 2, threads: "1:2", config: config) do |server|
      full_socket = server.connect
      full_socket.write("GET /full HTTP/1.1\r\nHost: test.com\r\n\r\n")
      greeting = full_socket.read_some(256, timeout: 5)
      assert_match(/\Aworker:\d+\z/, greeting)
      assert_includes server.worker_pids, greeting.split(":").last.to_i
      full_socket.write("ping")
      assert_equal "ack:ping", full_socket.read_some(256, timeout: 5)
      assert full_socket.closed_by_peer?(timeout: 5)

      ws_socket = server.connect
      ws_socket.write("GET /upgrade HTTP/1.1\r\nHost: test.com\r\n\r\n")
      resp = ws_socket.read_response(timeout: 5)
      assert_equal 101, resp.status
      ws_socket.write("hello")
      assert_equal "ws:hello", ws_socket.read_some(256, timeout: 5)
      assert ws_socket.closed_by_peer?(timeout: 5)
    end
  end
end
