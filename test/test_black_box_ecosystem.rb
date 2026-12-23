# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"
require "digest"
require "json"
require "openssl" if ::Puma::HAS_SSL

# Layer 5 ecosystem contracts and end-to-end TLS / cluster lifecycle coverage.
#
# Validates `Puma.stats` / control server JSON schemas under live load and
# saturation, control server token authorization, worker scaling (`TTIN`/`TTOU`),
# phased restart (`USR1`) under concurrent streaming and gated requests, and
# full HTTPS protocol / streaming / hijack / client-cert behavior through
# real `bin/puma` processes.
class TestBlackBoxEcosystem < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  ISO_8601_UTC = /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/
  SSL_DIR = File.expand_path("ssl", __dir__)
  CLIENT_CERT_DIR = File.expand_path("ssl/client_certs", __dir__)

  def test_single_mode_stats_schema_live_counts_and_saturation
    TCPServer.open(BlackBox::HOST, 0) do |gate|
      with_puma_server(
        rackup: "test/rackup/request_gate.ru",
        threads: "1:2",
        control: true,
        config: "date_header false\n",
        env: { "GATE_PORT" => gate.addr[1].to_s }
      ) do |server|
        idle = server.stats
        assert_match ISO_8601_UTC, idle["started_at"]
        assert_equal 0, idle["backlog"]
        assert_equal 1, idle["running"]
        assert_equal 2, idle["max_threads"]
        assert_equal 2, idle["pool_capacity"]
        assert_equal 0, idle["busy_threads"]
        assert_equal 0, idle["requests_count"]
        assert_equal Puma::Const::VERSION, idle.dig("versions", "puma")
        assert_equal RUBY_ENGINE, idle.dig("versions", "ruby", "engine")
        assert_equal RUBY_VERSION, idle.dig("versions", "ruby", "version")

        # Send 3 normal requests and verify requests_count increments accurately.
        3.times do
          resp = server.request("GET /fast HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
          assert_equal server.pid.to_s, resp.body
        end
        assert_equal 3, server.stats["requests_count"]

        # Saturate both threads and enqueue a 3rd request; stats must report saturation.
        held_sockets = Array.new(2) do
          s = server.connect
          s.write("GET /held HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
          s
        end

        releases = []
        begin
          2.times do
            assert gate.wait_readable(5), "held request did not enter the app"
            releases << gate.accept
          end

          queued = server.connect
          queued.write("GET /fast HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")

          saturated = nil
          wait_until("stats to reflect thread saturation", timeout: 5) do
            saturated = server.stats
            saturated["busy_threads"] >= 2 && saturated["pool_capacity"] == 0
          end
          assert_operator saturated["busy_threads"], :>=, 2
          assert_equal 0, saturated["pool_capacity"]
        ensure
          releases.each(&:close)
        end

        held_sockets.each { |s| assert_equal server.pid.to_s, s.read_response(timeout: 5).body }
        assert_equal server.pid.to_s, queued.read_response(timeout: 5).body

        drained = nil
        wait_until("stats to return to idle", timeout: 5) do
          drained = server.stats
          drained["busy_threads"] == 0 && drained["requests_count"] == 6
        end
        assert_equal 2, drained["pool_capacity"]
      end
    end
  end

  def test_cluster_mode_stats_live_counts_and_worker_scaling_signals
    skip_unless :fork
    skip_unless_signal_exist? :TTIN
    skip_unless_signal_exist? :TTOU

    config = <<~'RUBY'
      date_header false
      worker_check_interval 1
      app { |_env| [200, { "content-type" => "text/plain" }, ["pid=#{Process.pid}"]] }
    RUBY

    with_puma_server(workers: 2, threads: "1:2", control: true, config: config) do |server|
      initial = server.stats
      assert_equal 2, initial["workers"]
      assert_equal 2, initial["booted_workers"]
      assert_equal 0, initial["old_workers"]
      assert_equal 0, initial["phase"]
      assert_equal 2, initial["worker_status"].size

      6.times do
        resp = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal 200, resp.status
      end

      # Wait for periodic worker check-in to report aggregated requests_count == 6.
      total_requests = 0
      wait_until("cluster stats to reflect served requests", timeout: 5) do
        stats = server.stats
        total_requests = stats["worker_status"].sum { |w| w.dig("last_status", "requests_count").to_i }
        total_requests == 6
      end
      assert_equal 6, total_requests

      # TTIN scales cluster up by one worker; TTOU scales it back down.
      cursor = server.stdout_line_count
      server.send_signal(:TTIN)
      new_worker = server.wait_for_worker_pids(phase: 0, count: 1, timeout: 10, after_line: cursor).first
      refute_includes server.worker_pids, new_worker

      wait_until("cluster stats to report 3 booted workers", timeout: 5) do
        stats = server.stats
        stats["workers"] == 3 && stats["booted_workers"] == 3
      end

      server.send_signal(:TTOU)
      wait_until("cluster stats to report 2 booted workers after TTOU", timeout: 10) do
        stats = server.stats
        stats["workers"] == 2 && stats["booted_workers"] == 2
      end

      assert_equal 200, server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n").status
    end
  end

  def test_control_server_token_and_data_token_authorization_end_to_end
    config = <<~'RUBY'
      date_header false
      activate_control_app "tcp://127.0.0.1:0", { auth_token: "admin-secret", data_token: "metrics-secret" }
      app { |_env| [200, {}, ["ok"]] }
    RUBY

    with_puma_server(control: false, control_token: "admin-secret", config: config) do |server|
      server.wait_for_control_server(timeout: 5)

      # Missing and invalid tokens are rejected with 403.
      assert_equal 403, server.control_request("/stats", token: nil).status
      assert_equal 403, server.control_request("/stats", token: "wrong").status

      # data_token can read /stats via query param or Bearer header, but cannot invoke /stop.
      query_stats = server.control_request("/stats", token: "metrics-secret")
      assert_equal 200, query_stats.status
      assert_equal 4, JSON.parse(query_stats.body)["max_threads"]

      bearer_stats = server.control_request(
        "/stats",
        token: nil,
        headers: { "Authorization" => "Bearer metrics-secret" }
      )
      assert_equal 200, bearer_stats.status

      forbidden_stop = server.control_request(
        "/stop",
        token: nil,
        headers: { "Authorization" => "Bearer metrics-secret" }
      )
      assert_equal 403, forbidden_stop.status

      # Full auth_token via Bearer header succeeds on /stats.
      admin_stats = server.control_request(
        "/stats",
        token: nil,
        headers: { "Authorization" => "Bearer admin-secret" }
      )
      assert_equal 200, admin_stats.status
    end
  end

  def test_phased_restart_drains_inflight_and_sse_requests_while_serving_new_phase
    skip_unless :fork
    skip_unless_signal_exist? :USR1

    TCPServer.open(BlackBox::HOST, 0) do |gate|
      config = <<~RUBY
        require "socket"
        date_header false
        preload_app! false

        class GatedPhasedSSE
          def each
            yield "data: phase0-start-\#{Process.pid}\\n\\n"
            TCPSocket.open("127.0.0.1", #{gate.addr[1]}) do |s|
              s.puts(Process.pid)
              s.read
            end
            yield "data: phase0-end-\#{Process.pid}\\n\\n"
          end
        end

        app do |env|
          case env["PATH_INFO"]
          when "/hold"
            TCPSocket.open("127.0.0.1", #{gate.addr[1]}) do |s|
              s.puts(Process.pid)
              s.read
            end
            [200, { "content-type" => "text/plain" }, ["held:\#{Process.pid}"]]
          when "/sse"
            [200, { "content-type" => "text/event-stream" }, GatedPhasedSSE.new]
          else
            [200, { "content-type" => "text/plain" }, ["fast:\#{Process.pid}"]]
          end
        end
      RUBY

      with_puma_server(workers: 2, threads: "1:2", config: config) do |server|
        phase0_pids = server.worker_pids

        # Start one held request and one live SSE stream on phase 0 workers.
        hold_socket = server.connect
        hold_socket.write("GET /hold HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert gate.wait_readable(5), "held request did not enter phase-0 worker"
        hold_release = gate.accept

        sse_release = nil
        begin
          assert hold_release.wait_readable(5)
          hold_pid = hold_release.gets.to_i
          assert_includes phase0_pids, hold_pid

          sse_socket = server.connect
          sse_socket.write("GET /sse HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
          assert gate.wait_readable(5), "SSE request did not pause after chunk 1"
          sse_release = gate.accept
          assert sse_release.wait_readable(5)
          sse_pid = sse_release.gets.to_i
          assert_includes phase0_pids, sse_pid
          assert_includes sse_socket.read_until("phase0-start-#{sse_pid}\n\n", timeout: 5), "HTTP/1.1 200 OK"

          # Trigger phased restart while both requests are active; release them so workers drain cleanly.
          cursor = server.stdout_line_count
          server.send_signal(:USR1)
        ensure
          hold_release&.close
          sse_release&.close
        end

        assert_equal "held:#{hold_pid}", hold_socket.read_response(timeout: 10).body
        sse_tail = sse_socket.read_until_eof(timeout: 10)
        assert_includes sse_tail, "data: phase0-end-#{sse_pid}\n\n"
        assert sse_tail.end_with?("0\r\n\r\n")

        phase1_pids = server.wait_for_worker_pids(phase: 1, count: 2, timeout: 15, after_line: cursor)
        assert_empty(phase0_pids & phase1_pids)

        # Post-restart requests must be handled by the new phase-1 workers.
        fast = server.request("GET /fast HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal 200, fast.status
        assert_includes phase1_pids, fast.body.split(":").last.to_i
      end
    end
  end

  if ::Puma::HAS_SSL
    def test_mixed_tcp_and_ssl_listeners_set_distinct_rack_schemes
      config = <<~RUBY
        date_header false
        bind "tcp://127.0.0.1:0"
        #{ssl_bind_dsl}
        app do |env|
          [200, { "content-type" => "text/plain" }, ["\#{env["rack.url_scheme"]}|\#{env["HTTPS"].inspect}"]]
        end
      RUBY

      with_puma_server(bind: nil, config: config) do |server|
        http_resp = server.request(
          "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
          port: server.port
        )
        assert_equal "http|nil", http_resp.body

        https_resp = server.request(
          "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
          port: server.ssl_port,
          ssl_context: insecure_ssl_context
        )
        assert_equal "https|\"https\"", https_resp.body
      end
    end

    def test_https_keep_alive_pipelining_large_uploads_100_continue_and_early_hints
      config = <<~RUBY
        require "digest"
        date_header false
        early_hints true
        #{ssl_bind_dsl}

        app do |env|
          case env["PATH_INFO"]
          when "/upload"
            body = env["rack.input"].read
            [200, { "content-type" => "text/plain" }, ["\#{body.bytesize}:\#{Digest::SHA256.hexdigest(body)}"]]
          when "/hints"
            env["rack.early_hints"].call("Link" => "</app.css>; rel=preload")
            [200, { "content-type" => "text/plain" }, ["with-hints"]]
          else
            [200, { "content-type" => "text/plain" }, ["\#{env["PATH_INFO"]}:\#{env["rack.url_scheme"]}"]]
          end
        end
      RUBY

      with_puma_server(bind: nil, threads: "1:2", config: config) do |server|
        # Pipelined keep-alive requests in one TLS write
        pipe_socket = server.connect(ssl_context: insecure_ssl_context)
        pipe_socket.write(
          "GET /one HTTP/1.1\r\nHost: test.com\r\n\r\n" \
          "GET /two HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"
        )
        assert_equal "/one:https", pipe_socket.read_response.body
        assert_equal "/two:https", pipe_socket.read_response.body

        # Large fixed upload crossing tempfile threshold (> 150 KiB)
        payload = Random.new(4395).bytes(150 * 1024 + 17)
        expected = "#{payload.bytesize}:#{Digest::SHA256.hexdigest(payload)}"
        upload_req =
          "POST /upload HTTP/1.1\r\nHost: test.com\r\n" \
          "Content-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n".b + payload
        upload_resp = server.request(upload_req, ssl_context: insecure_ssl_context)
        assert_equal expected, upload_resp.body

        # Expect: 100-continue over TLS
        cont_socket = server.connect(ssl_context: insecure_ssl_context)
        cont_socket.write(
          "POST /upload HTTP/1.1\r\nHost: test.com\r\nExpect: 100-continue\r\n" \
          "Content-Length: 5\r\nConnection: close\r\n\r\n"
        )
        assert_equal 100, cont_socket.read_response.status
        cont_socket.write("hello")
        assert_equal "5:#{Digest::SHA256.hexdigest('hello')}", cont_socket.read_response.body

        # 103 Early Hints over TLS without leaking headers onto final 200
        hint_socket = server.connect(ssl_context: insecure_ssl_context)
        hint_socket.write("GET /hints HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        hint = hint_socket.read_response
        final = hint_socket.read_response
        assert_equal 103, hint.status
        assert_equal "</app.css>; rel=preload", hint.header("link")
        assert_equal 200, final.status
        assert_nil final.header("link")
        assert_equal "with-hints", final.body
      end
    end

    def test_https_cluster_mode_streaming_hijack_and_peer_cert_verification
      skip_unless :fork
      skip_if :jruby

      TCPServer.open(BlackBox::HOST, 0) do |gate|
        config = <<~RUBY
          require "socket"
          date_header false
          #{ssl_bind_dsl(client_certs: true, verify_mode: "peer")}

          class TLSGatedSSE
            def each
              yield "data: tls-1\\n\\n"
              TCPSocket.open("127.0.0.1", #{gate.addr[1]}) { |s| s.read }
              yield "data: tls-2\\n\\n"
            end
          end

          app do |env|
            case env["PATH_INFO"]
            when "/sse"
              [200, { "content-type" => "text/event-stream" }, TLSGatedSSE.new]
            when "/hijack"
              io = env["rack.hijack"].call
              io.write("tls-ready")
              io.flush
              io.to_io.wait_readable(5)
              io.write("tls-echo:\#{io.readpartial(256)}")
              io.flush
              io.close
              [200, {}, []]
            else
              cert = env["puma.peercert"]
              [200, { "content-type" => "text/plain" }, [cert ? cert.subject.to_s : "no-cert"]]
            end
          end
        RUBY

        with_puma_server(bind: nil, workers: 2, threads: "1:2", config: config) do |server|
          # 1. verify_mode: peer allows missing cert, exposes valid cert, and rejects expired cert.
          no_cert = server.request(
            "GET /cert HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
            ssl_context: insecure_ssl_context
          )
          assert_equal "no-cert", no_cert.body

          valid_cert = server.request(
            "GET /cert HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
            ssl_context: client_cert_ssl_context("client")
          )
          assert_equal "/DC=net/DC=puma/CN=localhost", valid_cert.body

          assert_raises(OpenSSL::SSL::SSLError, EOFError, IOError, Errno::ECONNRESET, Errno::ECONNABORTED) do
            server.request(
              "GET /cert HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
              ssl_context: client_cert_ssl_context("client_expired")
            )
          end

          # 2. SSE streaming flushes chunk 1 before chunk 2 over TLS in cluster mode.
          sse_socket = server.connect(ssl_context: insecure_ssl_context)
          sse_socket.write("GET /sse HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
          assert gate.wait_readable(5), "TLS SSE stream did not pause after chunk 1"
          release = gate.accept
          begin
            assert_includes sse_socket.read_until("data: tls-1\n\n", timeout: 5), "HTTP/1.1 200 OK"
          ensure
            release.close
          end
          tail = sse_socket.read_until_eof(timeout: 5)
          assert_includes tail, "data: tls-2\n\n"
          assert tail.end_with?("0\r\n\r\n")

          # 3. Full bidirectional rack.hijack over TLS in cluster mode.
          hijack_socket = server.connect(ssl_context: insecure_ssl_context)
          hijack_socket.write("GET /hijack HTTP/1.1\r\nHost: test.com\r\n\r\n")
          assert_equal "tls-ready", hijack_socket.read_some(256, timeout: 5)
          hijack_socket.write("secret-frame")
          assert_equal "tls-echo:secret-frame", hijack_socket.read_some(256, timeout: 5)
        end
      end
    end

    def test_silent_tcp_connections_on_ssl_bind_do_not_starve_https_clients
      config = <<~RUBY
        date_header false
        first_data_timeout 1
        #{ssl_bind_dsl}
        app { |env| [200, {}, [env["rack.url_scheme"]]] }
      RUBY

      with_puma_server(bind: nil, threads: "1:1", config: config) do |server|
        stalled = Array.new(4) { server.connect(port: server.ssl_port) }

        healthy = server.request(
          "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
          port: server.ssl_port,
          ssl_context: insecure_ssl_context,
          timeout: 4
        )
        assert_equal "https", healthy.body

        stalled.each do |sock|
          assert sock.closed_by_peer?(timeout: 4), "Silent TCP socket on SSL listener was not closed after timeout"
        end
      end
    end
  end

  private

  def ssl_bind_dsl(client_certs: false, verify_mode: "none")
    if Puma.jruby?
      dir = client_certs ? CLIENT_CERT_DIR : SSL_DIR
      <<~RUBY
        ssl_bind "127.0.0.1", "0", {
          keystore: #{File.join(dir, 'keystore.jks').inspect},
          keystore_pass: "jruby_puma",
          verify_mode: #{verify_mode.inspect}
        }
      RUBY
    elsif client_certs
      <<~RUBY
        ssl_bind "127.0.0.1", "0", {
          cert: #{File.join(CLIENT_CERT_DIR, 'server.crt').inspect},
          key: #{File.join(CLIENT_CERT_DIR, 'server.key').inspect},
          ca: #{File.join(CLIENT_CERT_DIR, 'ca.crt').inspect},
          verify_mode: #{verify_mode.inspect}
        }
      RUBY
    else
      <<~RUBY
        ssl_bind "127.0.0.1", "0", {
          cert: #{File.join(SSL_DIR, 'cert_puma.pem').inspect},
          key: #{File.join(SSL_DIR, 'puma_keypair.pem').inspect},
          verify_mode: #{verify_mode.inspect}
        }
      RUBY
    end
  end

  def insecure_ssl_context
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
    ctx
  end

  def client_cert_ssl_context(cert_name)
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.cert = OpenSSL::X509::Certificate.new(File.read(File.join(CLIENT_CERT_DIR, "#{cert_name}.crt")))
    ctx.key = OpenSSL::PKey::RSA.new(File.read(File.join(CLIENT_CERT_DIR, "#{cert_name}.key")))
    ctx.ca_file = File.join(CLIENT_CERT_DIR, "ca.crt")
    ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER
    ctx
  end
end
