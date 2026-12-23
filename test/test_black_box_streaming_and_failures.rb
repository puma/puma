# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"
require "digest"

# Layer 3 black-box end-to-end streaming, backpressure, timeout isolation,
# client disconnect, worker crash, and shutdown gauntlet.
#
# Tests externally observable invariants that must hold across any Puma
# internal architecture (classic server, rewritten reactor, or frontend proxy
# in front of Ruby workers).
class TestBlackBoxStreamingAndFailures < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  def test_sse_chunked_streaming_flushes_before_body_finishes_in_single_mode
    assert_sse_streaming_flushes_incrementally(workers: 0)
  end

  def test_sse_chunked_streaming_flushes_before_body_finishes_in_cluster_mode
    skip_unless :fork
    assert_sse_streaming_flushes_incrementally(workers: 2)
  end

  def test_rack3_callable_body_streaming_flushes_before_close_in_single_and_cluster_modes
    modes = [0]
    modes << 2 if HAS_FORK

    modes.each do |worker_count|
      TCPServer.open(BlackBox::HOST, 0) do |gate|
        config = <<~RUBY
          require "socket"
          date_header false
          app do |_env|
            stream = lambda do |io|
              io.write("chunk-1\\n")
              io.flush
              TCPSocket.open("127.0.0.1", #{gate.addr[1]}) { |s| s.read }
              io.write("chunk-2\\n")
              io.flush
              io.close
            end
            [200, { "content-type" => "text/plain" }, stream]
          end
        RUBY

        with_puma_server(workers: worker_count, threads: "1:2", config: config) do |server|
          socket = server.connect
          socket.write("GET /stream HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")

          assert gate.wait_readable(5), "stream did not pause after chunk 1"
          release = gate.accept
          begin
            # Chunk 1 must arrive while the app is still blocked before writing chunk 2.
            head_and_first = socket.read_until("chunk-1\n", timeout: 3)
            assert_includes head_and_first, "HTTP/1.1 200 OK\r\n"
            assert_includes head_and_first, "chunk-1\n"
          ensure
            release.close
          end

          tail = socket.read_until_eof(timeout: 5)
          assert_includes tail, "chunk-2\n"
        end
      end
    end
  end

  def test_app_exception_before_and_after_response_headers
    config = <<~'RUBY'
      date_header false

      class FailingEnumBody
        def each
          yield "first-part;"
          raise "boom mid-enum"
        end
      end

      app do |env|
        case env["PATH_INFO"]
        when "/before-head"
          raise "boom before headers"
        when "/mid-enum"
          [200, { "content-type" => "text/plain" }, FailingEnumBody.new]
        when "/mid-callable"
          body = lambda do |stream|
            stream.write("first-stream;")
            stream.flush
            raise "boom mid-callable"
          end
          [200, { "content-type" => "text/plain" }, body]
        when "/ok"
          [200, { "content-type" => "text/plain" }, ["healthy"]]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      before = server.request("GET /before-head HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 500, before.status

      # Raising inside Enumerable#each after headers must truncate cleanly with no 500 and no 0-chunk terminator.
      enum_socket = server.connect
      enum_socket.write("GET /mid-enum HTTP/1.1\r\nHost: test.com\r\n\r\n")
      enum_raw = enum_socket.read_until_eof(timeout: 5)
      assert_includes enum_raw, "HTTP/1.1 200 OK\r\n"
      assert_includes enum_raw, "first-part;"
      refute_includes enum_raw, "HTTP/1.1 500"
      refute enum_raw.end_with?("0\r\n\r\n"), "Failed chunked stream must not emit terminating 0-chunk"

      # Raising inside body.call(stream) after headers must truncate cleanly with no 500 appended.
      call_socket = server.connect
      call_socket.write("GET /mid-callable HTTP/1.1\r\nHost: test.com\r\n\r\n")
      call_raw = call_socket.read_until_eof(timeout: 5)
      assert_includes call_raw, "HTTP/1.1 200 OK\r\n"
      assert_includes call_raw, "first-stream;"
      refute_includes call_raw, "HTTP/1.1 500"

      # Server must stay healthy afterwards.
      ok = server.request("GET /ok HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, ok.status
      assert_equal "healthy", ok.body
    end
  end

  def test_body_close_raising_does_not_corrupt_responses_or_mask_original_error
    config = <<~'RUBY'
      $stdout.sync = true
      date_header false

      class CloseBoomArray < Array
        def close
          raise "close boom"
        end
      end

      class CloseBoomEnum
        def initialize(fail_each: false)
          @fail_each = fail_each
        end

        def each
          yield "streamed"
          raise "original each error" if @fail_each
        end

        def close
          raise "close boom"
        end
      end

      lowlevel_error_handler do |err, _env|
        $stdout.puts("LLEH:#{err.message}")
        [500, {}, ["handled"]]
      end

      app do |env|
        case env["PATH_INFO"]
        when "/close-boom"
          [200, {}, CloseBoomArray.new(["hello"])]
        when "/stream-close-boom"
          [200, {}, CloseBoomEnum.new]
        when "/both-boom"
          [200, {}, CloseBoomEnum.new(fail_each: true)]
        when "/after"
          [200, {}, ["second"]]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      # Keep-alive response where body#close raises still delivers clean response and keeps server healthy
      ka_socket = server.connect
      ka_socket.write("GET /close-boom HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal "hello", ka_socket.read_response.body
      ka_socket.write("GET /after HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "second", ka_socket.read_response.body

      # Connection: close response where body#close raises
      close_resp = server.request("GET /close-boom HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "hello", close_resp.body

      # Pipelined streamed response where body#close raises
      pipe_socket = server.connect
      pipe_socket.write(
        "GET /stream-close-boom HTTP/1.1\r\nHost: test.com\r\n\r\n" \
        "GET /after HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"
      )
      assert_equal "streamed", pipe_socket.read_response.decoded_body
      assert_equal "second", pipe_socket.read_response.body

      # When both body#each and body#close raise, original error is preserved
      both_socket = server.connect
      both_socket.write("GET /both-boom HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      both_socket.read_until_eof(timeout: 5)
      assert server.wait_for_stdout("LLEH:original each error", timeout: 5)
    end
  end

  def test_client_disconnect_mid_upload_does_not_invoke_app_with_truncated_body
    config = <<~'RUBY'
      $stdout.sync = true
      date_header false
      app do |env|
        body = env["rack.input"] ? env["rack.input"].read : ""
        $stdout.puts("UPLOAD_APP_CALLED:#{env["PATH_INFO"]}:#{body.bytesize}")
        [200, {}, ["ok:#{body.bytesize}"]]
      end
    RUBY

    with_puma_server(config: config, threads: "1:1") do |server|
      aborted = server.connect
      aborted.write(
        "POST /aborted HTTP/1.1\r\nHost: test.com\r\nContent-Length: 100000\r\n\r\npartial"
      )
      aborted.close

      # Healthy request immediately succeeds on the sole thread; aborted upload never invoked app.
      ok = server.request("POST /complete HTTP/1.1\r\nHost: test.com\r\nContent-Length: 4\r\nConnection: close\r\n\r\ndone")
      assert_equal "ok:4", ok.body
      assert server.wait_for_stdout("UPLOAD_APP_CALLED:/complete:4", timeout: 5)
      refute_includes server.stdout, "UPLOAD_APP_CALLED:/aborted:"
    end
  end

  def test_client_disconnect_mid_streaming_response_frees_worker_thread
    config = <<~'RUBY'
      $stdout.sync = true
      date_header false
      app do |env|
        if env["PATH_INFO"] == "/stream"
          body = lambda do |io|
            begin
              10_000.times do |i|
                io.write("data: event-#{i}-#{'x' * 2048}\n\n")
                io.flush
                sleep 0.01
              end
            rescue IOError, SystemCallError
              $stdout.puts("STREAM_CLIENT_DISCONNECTED")
            ensure
              io.close rescue nil
            end
          end
          [200, { "content-type" => "text/event-stream" }, body]
        else
          [200, { "content-type" => "text/plain" }, ["free"]]
        end
      end
    RUBY

    with_puma_server(config: config, threads: "1:1") do |server|
      socket = server.connect
      socket.write("GET /stream HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")

      first = socket.read_until("event-0-", timeout: 5)
      assert_includes first, "HTTP/1.1 200 OK"
      socket.close

      assert server.wait_for_stdout("STREAM_CLIENT_DISCONNECTED", timeout: 5)

      # The single thread must now be free to handle subsequent requests promptly.
      follow_up = server.request("GET /ok HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n", timeout: 5)
      assert_equal 200, follow_up.status
      assert_equal "free", follow_up.body
    end
  end

  def test_worker_sigkill_before_response_headers_respawns_worker_and_recovers
    skip_unless :fork
    skip_unless_signal_exist? :KILL

    TCPServer.open(BlackBox::HOST, 0) do |gate|
      config = <<~RUBY
        require "socket"
        date_header false
        app do |env|
          if env["PATH_INFO"] == "/hold"
            TCPSocket.open("127.0.0.1", #{gate.addr[1]}) do |s|
              s.puts(Process.pid)
              s.read
            end
          end
          [200, { "content-type" => "text/plain" }, ["pid=\#{Process.pid}"]]
        end
      RUBY

      with_puma_server(workers: 2, threads: "1:2", config: config) do |server|
        line_cursor = server.stdout_line_count
        socket = server.connect
        socket.write("GET /hold HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")

        assert gate.wait_readable(5), "worker did not enter /hold"
        release = gate.accept
        begin
          assert release.wait_readable(5), "worker did not report its PID"
          victim_pid = release.gets.to_i
          assert_includes server.worker_pids, victim_pid

          Process.kill(:KILL, victim_pid)
        ensure
          release.close
        end

        # Client must see a clean EOF/reset or 502 promptly rather than hanging.
        raw = socket.read_until_eof(timeout: 5)
        unless raw.empty?
          assert_match(/\AHTTP\/1\.[01] 502 /, raw)
        end

        # Cluster must respawn a replacement worker with a new PID.
        replacement = server.wait_for_worker_pids(phase: 0, count: 1, timeout: 10, after_line: line_cursor).first
        refute_equal victim_pid, replacement

        # Subsequent requests succeed cleanly.
        healthy = server.request("GET /ok HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n", timeout: 5)
        assert_equal 200, healthy.status
        assert_match(/\Apid=\d+\z/, healthy.body)
      end
    end
  end

  def test_worker_sigkill_after_response_headers_truncates_cleanly_without_502_or_500
    skip_unless :fork
    skip_unless_signal_exist? :KILL

    TCPServer.open(BlackBox::HOST, 0) do |gate|
      config = <<~RUBY
        require "socket"
        date_header false

        class CrashMidStreamBody
          def each
            yield "event: start\\ndata: chunk-1:\#{Process.pid}\\n\\n"
            TCPSocket.open("127.0.0.1", #{gate.addr[1]}) { |s| s.read }
            yield "event: end\\ndata: chunk-2\\n\\n"
          end
        end

        app do |env|
          if env["PATH_INFO"] == "/stream"
            [200, { "content-type" => "text/event-stream" }, CrashMidStreamBody.new]
          else
            [200, { "content-type" => "text/plain" }, ["recovered"]]
          end
        end
      RUBY

      with_puma_server(workers: 2, threads: "1:2", config: config) do |server|
        line_cursor = server.stdout_line_count
        socket = server.connect
        socket.write("GET /stream HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")

        assert gate.wait_readable(5), "worker did not pause mid-stream"
        release = gate.accept
        begin
          prefix = socket.read_until("\n\n", timeout: 5)
          assert_includes prefix, "HTTP/1.1 200 OK\r\n"
          victim_pid = prefix[/chunk-1:(\d+)/, 1].to_i
          assert_includes server.worker_pids, victim_pid

          Process.kill(:KILL, victim_pid)
        ensure
          release.close
        end

        remainder = socket.read_until_eof(timeout: 5)
        refute_includes remainder, "HTTP/1.1 502"
        refute_includes remainder, "HTTP/1.1 500"
        refute remainder.end_with?("0\r\n\r\n"), "Killed worker stream must not look cleanly terminated"

        replacement = server.wait_for_worker_pids(phase: 0, count: 1, timeout: 10, after_line: line_cursor).first
        refute_equal victim_pid, replacement

        ok = server.request("GET /ok HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n", timeout: 5)
        assert_equal 200, ok.status
        assert_equal "recovered", ok.body
      end
    end
  end

  def test_slow_reader_large_streaming_download_preserves_integrity_and_does_not_block_fast_client
    chunk_count = 32
    chunk_size = 64 * 1024
    expected_sha = Digest::SHA256.hexdigest(
      Array.new(chunk_count) { |i| format("%08d", i) * (chunk_size / 8) }.join
    )

    config = <<~RUBY
      date_header false
      CHUNK_COUNT = #{chunk_count}
      CHUNK_SIZE = #{chunk_size}

      class LargeStreamBody
        def each
          CHUNK_COUNT.times do |i|
            yield format("%08d", i) * (CHUNK_SIZE / 8)
          end
        end
      end

      app do |env|
        if env["PATH_INFO"] == "/download"
          [200, { "content-type" => "application/octet-stream" }, LargeStreamBody.new]
        else
          [200, { "content-type" => "text/plain" }, ["fast-ok"]]
        end
      end
    RUBY

    with_puma_server(threads: "1:2", config: config) do |server|
      slow = server.connect
      slow.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 128 * 1024) rescue nil
      slow.write("GET /download HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")

      # Give the server a moment to fill buffers and enter write backpressure.
      sleep 0.1

      # Fast client must complete concurrently without being blocked by the slow download.
      fast = server.request("GET /fast HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n", timeout: 5)
      assert_equal 200, fast.status
      assert_equal "fast-ok", fast.body

      download = slow.read_response(timeout: 15)
      assert_equal 200, download.status
      assert download.chunked?
      assert_equal expected_sha, Digest::SHA256.hexdigest(download.decoded_body)
    end
  end

  def test_silent_tcp_connections_do_not_starve_healthy_clients_and_time_out
    config = <<~'RUBY'
      date_header false
      first_data_timeout 1
      app { |_env| [200, {}, ["healthy"]] }
    RUBY

    with_puma_server(threads: "1:1", config: config) do |server|
      stalled = Array.new(5) { server.connect }

      # With only 1 worker thread, 5 silent sockets must not prevent a normal request from completing immediately.
      healthy = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n", timeout: 3)
      assert_equal 200, healthy.status
      assert_equal "healthy", healthy.body

      # All silent connections must be closed after first_data_timeout.
      stalled.each do |sock|
        raw = sock.read_until_eof(timeout: 4)
        assert(raw.empty? || raw.start_with?("HTTP/1.1 408"), "Expected EOF or 408 for silent socket, got #{raw.inspect}")
        assert sock.closed_by_peer?(timeout: 2)
      end
    end
  end

  def test_trickled_headers_partial_pipeline_and_body_timeout_and_keep_alive_deadline_reset
    config = <<~'RUBY'
      date_header false
      first_data_timeout 1
      persistent_timeout 10
      app { |env| [200, {}, [env["PATH_INFO"]]] }
    RUBY

    with_puma_server(threads: "1:2", config: config) do |server|
      # 1. Dripping incomplete headers past first_data_timeout closes the connection promptly.
      dripper = server.connect
      dripper.write("GET /slow HTTP/1.1\r\nHost: test.com\r\nX-Drip: ")
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      closed = false
      8.times do
        sleep 0.35
        begin
          dripper.write("a")
        rescue SystemCallError, IOError
          closed = true
          break
        end
        if dripper.closed_by_peer?(timeout: 0.05)
          closed = true
          break
        end
      end
      assert closed, "Connection stayed open while dripping headers past first_data_timeout"
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 3.0

      # 2. Incomplete body after complete headers times out with 408 Request Timeout.
      body_stalled = server.connect
      body_stalled.write("POST /body HTTP/1.1\r\nHost: test.com\r\nContent-Length: 100\r\n\r\npart")
      body_resp = body_stalled.read_response(timeout: 4)
      assert_equal 408, body_resp.status
      assert body_stalled.closed_by_peer?(timeout: 2)

      # 3. Partial pipelined request after a complete request expires at first_data_timeout, not persistent_timeout.
      partial_pipe = server.connect
      partial_pipe.write("GET /first HTTP/1.1\r\nHost: test.com\r\n\r\nGET /second HTTP/1.1\r\n")
      assert_equal "/first", partial_pipe.read_response.body
      assert partial_pipe.closed_by_peer?(timeout: 3), "Partial pipelined request outlived first_data_timeout"

      # 4. Header deadline resets cleanly for a second request on a keep-alive connection.
      ka_socket = server.connect
      ka_socket.write("GET /one HTTP/1.1\r\n")
      sleep 0.3
      ka_socket.write("Host: test.com\r\n\r\n")
      assert_equal "/one", ka_socket.read_response.body

      sleep 1.2
      ka_socket.write("GET /two HTTP/1.1\r\n")
      sleep 0.3
      ka_socket.write("Host: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "/two", ka_socket.read_response.body
    end
  end

  def test_mixed_timeouts_slow_trickling_request_does_not_delay_idle_keep_alive_expiry
    config = <<~'RUBY'
      date_header false
      first_data_timeout 5
      persistent_timeout 1
      app { |_env| [200, {}, ["ok"]] }
    RUBY

    with_puma_server(threads: "1:2", config: config) do |server|
      # Establish an idle keep-alive connection whose persistent_timeout is 1s.
      idle_socket = server.connect
      idle_socket.write("GET /idle HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal "ok", idle_socket.read_response.body

      # Meanwhile, another client continuously trickles body bytes on a slow upload.
      stop_trickle = false
      trickler = Thread.new do
        slow = server.connect
        slow.write("POST /slow HTTP/1.1\r\nHost: test.com\r\nContent-Length: 1000\r\n\r\n")
        until stop_trickle
          slow.write("a")
          sleep 0.1
        end
      rescue IOError, SystemCallError
        nil
      end

      begin
        # Idle connection must expire promptly around persistent_timeout (1s), unaffected by trickler.
        assert idle_socket.closed_by_peer?(timeout: 3),
          "Idle keep-alive timeout was delayed by a concurrent slow trickling request"
      ensure
        stop_trickle = true
        trickler.join(3)
      end
    end
  end

  def test_sigterm_closes_idle_connections_and_bounds_slow_uploads_with_shutdown_body_timeout
    skip_unless_signal_exist? :TERM

    config = <<~'RUBY'
      date_header false
      persistent_timeout 30
      first_data_timeout 10
      shutdown_body_timeout 0
      raise_exception_on_sigterm false
      app { |_env| [200, {}, ["ok"]] }
    RUBY

    with_puma_server(threads: "1:2", config: config) do |server|
      idle = server.connect
      idle.write("GET / HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal "ok", idle.read_response.body

      slow_upload = server.connect
      slow_upload.write("POST /upload HTTP/1.1\r\nHost: test.com\r\nContent-Length: 10000\r\n\r\npart")

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      server.send_signal(:TERM)

      status = server.wait_for_exit(timeout: 5)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      refute_nil status, "Server did not exit promptly on SIGTERM"
      assert_equal 0, status.exitstatus
      assert_operator elapsed, :<, 4.0
      assert idle.closed_by_peer?(timeout: 2), "Idle keep-alive socket was not closed on shutdown"
    end
  end

  def test_force_shutdown_after_bounds_hung_inflight_request_with_custom_lowlevel_error
    skip_unless_signal_exist? :TERM

    TCPServer.open(BlackBox::HOST, 0) do |gate|
      config = <<~'RUBY'
        date_header false
        force_shutdown_after 1
        raise_exception_on_sigterm false

        lowlevel_error_handler do |err, _env, status|
          [status, { "content-type" => "application/json" }, ["{\"error\":\"#{err.class}\"}"]]
        end
      RUBY

      with_puma_server(
        rackup: "test/rackup/request_gate.ru",
        threads: "1:2",
        config: config,
        env: { "GATE_PORT" => gate.addr[1].to_s }
      ) do |server|
        socket = server.connect
        socket.write("GET /held HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")

        assert gate.wait_readable(5), "request did not enter the app"
        release = gate.accept
        begin
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          server.send_signal(:TERM)

          response = socket.read_response(timeout: 5)
          status = server.wait_for_exit(timeout: 5)
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

          assert_equal 503, response.status
          assert_equal "application/json", response.header("content-type")
          assert_includes response.body, "ForceShutdown"
          refute_nil status
          assert_operator elapsed, :<, 5.0
        ensure
          release.close
        end
      end
    end
  end

  private

  def assert_sse_streaming_flushes_incrementally(workers:)
    TCPServer.open(BlackBox::HOST, 0) do |gate|
      config = <<~RUBY
        require "socket"
        date_header false

        class GatedSSEBody
          def each
            yield "event: ping\\ndata: 1\\n\\n"
            TCPSocket.open("127.0.0.1", #{gate.addr[1]}) { |s| s.read }
            yield "event: ping\\ndata: 2\\n\\n"
          end
        end

        app do |_env|
          [200, { "content-type" => "text/event-stream", "cache-control" => "no-cache" }, GatedSSEBody.new]
        end
      RUBY

      with_puma_server(workers: workers, threads: "1:2", config: config) do |server|
        socket = server.connect
        socket.write("GET /events HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")

        assert gate.wait_readable(5), "SSE stream did not pause after chunk 1"
        release = gate.accept
        begin
          # Event 1 must be flushed to the client promptly BEFORE event 2 is produced.
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          first_part = socket.read_until("data: 1\n\n", timeout: 3)
          flush_elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

          assert_includes first_part, "HTTP/1.1 200 OK\r\n"
          assert_includes first_part.downcase, "transfer-encoding: chunked\r\n"
          assert_includes first_part, "event: ping\ndata: 1\n\n"
          assert_operator flush_elapsed, :<, 2.0, "SSE chunk 1 was buffered instead of flushed promptly"
        ensure
          release.close
        end

        # Now that the gate is released, event 2 and clean chunked termination arrive.
        rest = socket.read_until_eof(timeout: 5)
        assert_includes rest, "event: ping\ndata: 2\n\n"
        assert rest.end_with?("0\r\n\r\n"), "Expected clean chunked EOF terminator, got #{rest.inspect}"
      end
    end
  end
end
