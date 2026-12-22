# frozen_string_literal: true

require_relative "helper"

if ::Puma::HAS_SSL
  require "digest"
  require "openssl"
  require "puma/binder"
  require "puma/configuration"
  require "puma/server"
  require "rack"
  require "rack/body_proxy"
  require "rbconfig"
  require "socket"
  require "tempfile"
  require "timeout"
  require_relative "helpers/test_puma/puma_socket"
end

module SSLBlackBoxHelper
  SSL_DIR = File.expand_path("ssl", __dir__)
  CLIENT_CERT_DIR = File.expand_path("ssl/client_certs", __dir__)
  CHAIN_CERT_DIR = File.expand_path("ssl/chain_cert", __dir__)

  def default_ssl_opts(client_certs: false)
    if Puma.jruby?
      dir = client_certs ? CLIENT_CERT_DIR : SSL_DIR
      {
        keystore: File.join(dir, "keystore.jks"),
        keystore_pass: "jruby_puma",
        verify_mode: "none"
      }
    elsif client_certs
      {
        cert: File.join(CLIENT_CERT_DIR, "server.crt"),
        key: File.join(CLIENT_CERT_DIR, "server.key"),
        ca: File.join(CLIENT_CERT_DIR, "ca.crt"),
        verify_mode: "none"
      }
    else
      {
        cert: File.join(SSL_DIR, "cert_puma.pem"),
        key: File.join(SSL_DIR, "puma_keypair.pem"),
        verify_mode: "none"
      }
    end
  end

  def start_ssl_server(app: nil, host: TestPuma::HOST4, ssl_opts: {}, server_opts: {}, client_certs: false)
    app ||= ->(env) { [200, { "content-type" => "text/plain" }, [env["rack.url_scheme"]]] }
    opts = default_ssl_opts(client_certs: client_certs).merge(ssl_opts)

    @log_writer = Puma::LogWriter.strings
    config = Puma::Configuration.new do |c|
      c.ssl_bind host, 0, opts
    end
    config.clamp

    @binder = Puma::Binder.new(@log_writer, config.options)
    @binder.parse(config.options[:binds], @log_writer)

    merged_server_opts = {
      log_writer: @log_writer,
      min_threads: 1,
      max_threads: 1
    }.merge(server_opts)

    @server = Puma::Server.new(app, nil, merged_server_opts)
    @server.inherit_binder(@binder)
    @bind_port = @server.connected_ports[0]
    @server.run
    @server
  end

  def stop_ssl_server
    @server&.stop(true)
    @binder&.close
    @server = nil
    @binder = nil
  end

  def client_cert_ctx(cert_name: "client", ca_name: "ca", verify_mode: OpenSSL::SSL::VERIFY_PEER, &block)
    new_ctx do |ctx|
      ctx.cert = OpenSSL::X509::Certificate.new(File.read(File.join(CLIENT_CERT_DIR, "#{cert_name}.crt")))
      ctx.key = OpenSSL::PKey::RSA.new(File.read(File.join(CLIENT_CERT_DIR, "#{cert_name}.key")))
      ctx.ca_file = File.join(CLIENT_CERT_DIR, "#{ca_name}.crt") if ca_name
      ctx.verify_mode = verify_mode
      yield ctx if block
    end
  end

  def open_fd_count
    if Dir.exist?("/proc/self/fd")
      Dir.children("/proc/self/fd").size
    elsif Dir.exist?("/dev/fd")
      Dir.children("/dev/fd").size
    end
  end

  def socket_closed_by_peer?(sock, timeout: 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return false if remaining <= 0

      next unless sock.wait_readable([remaining, 0.1].min)

      data = sock.read_nonblock(1024, exception: false)
      return true if data.nil?
    end
  rescue Errno::ECONNRESET, Errno::ECONNABORTED, EOFError, IOError
    true
  end
end if ::Puma::HAS_SSL

class TestSSLHandshakeAndReactor < PumaTest
  parallelize_me!

  include TestPuma
  include TestPuma::PumaSocket
  include SSLBlackBoxHelper

  def setup
    @server = nil
    @binder = nil
  end

  def teardown
    stop_ssl_server
  end

  def test_silent_tcp_connections_do_not_block_server_or_pin_threads_with_reactor
    start_ssl_server(server_opts: { queue_requests: true, first_data_timeout: 1, min_threads: 1, max_threads: 1 })

    stalled = Array.new(5) { new_socket(host: HOST4) }
    reactor = @server.instance_variable_get(:@reactor)
    assert poll_until(timeout: 1) { reactor.reactor_size == stalled.size && @server.stats[:busy_threads].zero? },
      "Silent TCP connections on SSL listener should not pin worker threads"

    assert_equal "https", send_http_read_resp_body(host: HOST4, ctx: new_ctx, timeout: 5)

    stalled.each do |sock|
      assert socket_closed_by_peer?(sock, timeout: 4),
        "Silent TCP connection was not closed after first_data_timeout"
    end
  end

  def test_silent_tcp_connection_times_out_without_reactor
    start_ssl_server(server_opts: { queue_requests: false, first_data_timeout: 1, min_threads: 1, max_threads: 2 })

    stalled = new_socket(host: HOST4)
    assert_equal "https", send_http_read_resp_body(host: HOST4, ctx: new_ctx, timeout: 5)
    assert socket_closed_by_peer?(stalled, timeout: 4),
      "Silent TCP connection was not closed after first_data_timeout with queue_requests: false"
  end

  def test_partial_client_hello_does_not_block_server_or_pin_threads
    start_ssl_server(server_opts: { queue_requests: true, first_data_timeout: 1, min_threads: 1, max_threads: 1 })

    # TLS record header (Handshake, TLS 1.0 record version, 200 bytes length) with no body yet.
    partial_hello = "\x16\x03\x01\x00\xc8".b
    stalled = Array.new(5) do
      sock = new_socket(host: HOST4)
      sock.syswrite(partial_hello)
      sock
    end
    reactor = @server.instance_variable_get(:@reactor)
    assert poll_until(timeout: 1) { reactor.reactor_size == stalled.size && @server.stats[:busy_threads].zero? },
      "Partial TLS ClientHello should not pin worker threads"

    assert_equal "https", send_http_read_resp_body(host: HOST4, ctx: new_ctx, timeout: 5)

    stalled.each do |sock|
      assert socket_closed_by_peer?(sock, timeout: 4),
        "Partial ClientHello connection was not closed after first_data_timeout"
    end
  end

  def test_trickled_client_hello_completes_handshake
    start_ssl_server(server_opts: { queue_requests: true, first_data_timeout: 5, min_threads: 1, max_threads: 1 })

    # Proxy the raw TCP stream so we can trickle the real OpenSSL ClientHello bytes.
    proxy_listener = TCPServer.new(HOST4, 0)
    proxy_port = proxy_listener.addr[1]

    proxy_thread = Thread.new do
      client_side = proxy_listener.accept
      server_side = TCPSocket.new(HOST4, @bind_port)

      c2s = Thread.new do
        first_chunk = true
        while (data = client_side.readpartial(4096))
          if first_chunk
            first_chunk = false
            data.bytes.each_slice(64) do |slice|
              server_side.syswrite(slice.pack("C*"))
              sleep 0.005
            end
          else
            server_side.syswrite(data)
          end
        end
      rescue EOFError, IOError, SystemCallError
      ensure
        server_side.close_write rescue nil
      end

      s2c = Thread.new do
        while (data = server_side.readpartial(4096))
          client_side.syswrite(data)
        end
      rescue EOFError, IOError, SystemCallError
      ensure
        client_side.close_write rescue nil
      end

      c2s.join
      s2c.join
      client_side.close rescue nil
      server_side.close rescue nil
    end

    skt = send_http(
      "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
      host: HOST4,
      port: proxy_port,
      ctx: new_ctx
    )
    body = skt.read_response(timeout: 10).body
    skt.close
    assert_equal "https", body
  ensure
    proxy_listener&.close rescue nil
    proxy_thread&.join(5)
  end

  def test_stalled_handshake_with_cert_chain_and_small_recv_buffer_does_not_block_server
    skip_if :jruby

    start_ssl_server(
      ssl_opts: {
        cert: File.join(CHAIN_CERT_DIR, "cert_chain.pem"),
        key: File.join(CHAIN_CERT_DIR, "cert.key"),
        verify_mode: "none"
      },
      server_opts: { queue_requests: true, first_data_timeout: 1, min_threads: 1, max_threads: 1 }
    )

    # Capture a real ClientHello from an OpenSSL client, then replay it on a raw socket
    # with a small receive buffer and never read the server's handshake response.
    capture_server = TCPServer.new(HOST4, 0)
    client_hello = nil
    capturer = Thread.new do
      peer = capture_server.accept
      client_hello = peer.readpartial(4096)
      peer.close
    end
    probe = Thread.new do
      tcp = TCPSocket.new(HOST4, capture_server.addr[1])
      ssl = OpenSSL::SSL::SSLSocket.new(tcp, new_ctx)
      ssl.sync_close = true
      ssl.connect rescue nil
      ssl.close rescue nil
    end
    capturer.join(5)
    probe.join(5)
    capture_server.close

    refute_nil client_hello

    raw = new_socket(host: HOST4)
    raw.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 1024) rescue nil
    raw.syswrite(client_hello)
    assert raw.wait_readable(2), "server did not start the TLS handshake"

    assert_equal "https", send_http_read_resp_body(host: HOST4, ctx: new_ctx, timeout: 5)
    assert socket_closed_by_peer?(raw, timeout: 4)
  end

  def test_graceful_shutdown_drains_inflight_https_request
    entered = Queue.new
    release = Queue.new
    app = lambda do |_env|
      entered << true
      release.pop
      [200, { "content-type" => "text/plain" }, ["drained"]]
    end

    start_ssl_server(app: app, server_opts: { min_threads: 1, max_threads: 2 })

    req_thread = Thread.new do
      send_http_read_resp_body(
        "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
        host: HOST4,
        ctx: new_ctx,
        timeout: 10
      )
    end

    Timeout.timeout(5) { entered.pop }
    @server.stop
    wait_until("server shutdown", timeout: 5) { @server.shutting_down? }
    release.close

    assert_equal "drained", req_thread.value
    assert @server.thread.join(5), "server did not drain the HTTPS request"
  ensure
    release.close
  end
end if ::Puma::HAS_SSL

class TestSSLProtocolAndBodies < PumaTest
  parallelize_me!

  include TestPuma
  include TestPuma::PumaSocket
  include SSLBlackBoxHelper

  def setup
    @server = nil
    @binder = nil
  end

  def teardown
    stop_ssl_server
  end

  def test_pipelined_requests_in_single_tls_record_do_not_stall
    app = ->(env) { [200, { "content-type" => "text/plain" }, [env["PATH_INFO"]]] }
    start_ssl_server(
      app: app,
      server_opts: { persistent_timeout: 20, first_data_timeout: 20, min_threads: 1, max_threads: 1 }
    )

    skt = new_socket(host: HOST4, ctx: new_ctx)
    pipelined =
      "GET /one HTTP/1.1\r\nHost: test.com\r\n\r\n" \
      "GET /two HTTP/1.1\r\nHost: test.com\r\n\r\n" \
      "GET /three HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    skt.syswrite(pipelined)

    raw = +""
    Timeout.timeout(5) do
      loop do
        chunk = skt.readpartial(4096)
        raw << chunk
      end
    rescue EOFError
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_operator elapsed, :<, 5, "Pipelined HTTPS requests stalled (likely buffered plaintext deadlock)"
    assert_includes raw, "\r\n\r\n/one"
    assert_includes raw, "\r\n\r\n/two"
    assert_includes raw, "\r\n\r\n/three"
  end

  def test_pipelined_request_after_a_separate_tls_body_read
    app = lambda do |env|
      body = env["REQUEST_METHOD"] == "POST" ? env["rack.input"].read : env["PATH_INFO"]
      [200, { "content-type" => "text/plain" }, [body]]
    end
    start_ssl_server(app: app)

    skt = new_socket(host: HOST4, ctx: new_ctx)
    skt << "POST /first HTTP/1.1\r\nHost: test.com\r\nExpect: 100-continue\r\nContent-Length: 5\r\n\r\n"
    assert_equal "HTTP/1.1 100 Continue", skt.read_response(timeout: 5).status

    skt << "helloGET /second HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"
    raw = Timeout.timeout(5) { skt.read }
    assert_includes raw, "\r\n\r\nhelloHTTP/1.1 200 OK"
    assert raw.end_with?("\r\n\r\n/second")
  end

  def test_keep_alive_multiple_requests_preserve_https_env_and_peercert
    app = lambda do |env|
      cert = env["puma.peercert"]
      body = [
        env["PATH_INFO"],
        env["rack.url_scheme"],
        env["HTTPS"],
        cert.is_a?(OpenSSL::X509::Certificate),
        cert&.subject.to_s
      ].join("|")
      [200, { "content-type" => "text/plain" }, [body]]
    end

    start_ssl_server(
      app: app,
      client_certs: true,
      ssl_opts: { verify_mode: "force_peer" },
      server_opts: { min_threads: 1, max_threads: 2 }
    )

    skt = new_socket(host: HOST4, ctx: client_cert_ctx)

    %w[/first /second /third].each_with_index do |path, idx|
      conn_hdr = idx == 2 ? "Connection: close\r\n" : ""
      skt << "GET #{path} HTTP/1.1\r\nHost: test.com\r\n#{conn_hdr}\r\n"
      resp = skt.read_response(timeout: 5)
      assert_equal "#{path}|https|https|true|/DC=net/DC=puma/CN=localhost", resp.body
    end
  end

  def test_large_post_body_crossing_chunk_size_and_tempfile_threshold
    app = lambda do |env|
      body = env["rack.input"].read
      digest = Digest::SHA256.hexdigest(body)
      [200, { "content-type" => "text/plain" }, ["#{body.bytesize}:#{digest}"]]
    end

    start_ssl_server(app: app, server_opts: { min_threads: 1, max_threads: 2 })

    # 32KB crosses Puma::Const::CHUNK_SIZE (16KB); 200KB crosses MAX_BODY (112KB Tempfile).
    [32 * 1024 + 137, 200 * 1024 + 313].each do |size|
      payload = Random.new(size).bytes(size)
      expected = "#{size}:#{Digest::SHA256.hexdigest(payload)}"
      req = "POST /upload HTTP/1.1\r\nHost: test.com\r\nContent-Length: #{size}\r\nConnection: close\r\n\r\n"

      # Send headers + body in awkward 3,000-byte writes across TLS record boundaries.
      skt = new_socket(host: HOST4, ctx: new_ctx)
      full = req.b + payload
      offset = 0
      while offset < full.bytesize
        slice = full.byteslice(offset, 3_000)
        offset += skt.syswrite(slice)
      end

      assert_equal expected, skt.read_response(timeout: 10).body
    end
  end

  def test_chunked_request_body_over_ssl_including_tempfile_spillover
    app = lambda do |env|
      body = env["rack.input"].read
      digest = Digest::SHA256.hexdigest(body)
      [200, { "content-type" => "text/plain" }, ["#{body.bytesize}:#{digest}:#{env['CONTENT_LENGTH']}"]]
    end

    start_ssl_server(app: app, server_opts: { min_threads: 1, max_threads: 2 })

    size = 150 * 1024 + 91
    payload = Random.new(99).bytes(size)
    expected = "#{size}:#{Digest::SHA256.hexdigest(payload)}:#{size}"

    skt = new_socket(host: HOST4, ctx: new_ctx)
    skt << "POST /chunked HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"

    offset = 0
    while offset < payload.bytesize
      chunk = payload.byteslice(offset, 4_097)
      offset += chunk.bytesize
      skt << "#{chunk.bytesize.to_s(16)}\r\n#{chunk}\r\n"
    end
    skt << "0\r\n\r\n"

    assert_equal expected, skt.read_response(timeout: 10).body
  end

  def test_expect_100_continue_over_ssl
    app = lambda do |env|
      [200, { "content-type" => "text/plain" }, [env["rack.input"].read]]
    end

    start_ssl_server(app: app, server_opts: { min_threads: 1, max_threads: 2 })

    payload = "hello over 100-continue"
    skt = new_socket(host: HOST4, ctx: new_ctx)
    skt << "POST /continue HTTP/1.1\r\nHost: test.com\r\nExpect: 100-continue\r\nContent-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n"

    interim = skt.read_response(timeout: 5)
    assert_includes interim, "HTTP/1.1 100 Continue"

    skt << payload
    final = skt.read_response(timeout: 5)
    assert_equal payload, final.body
  end

  def test_expect_100_continue_callback_rejection_over_ssl
    app = ->(_env) { flunk "App should not be called when continue_callback rejects" }
    cb = ->(_env) { [417, { "content-type" => "text/plain" }, ["rejected"]] }

    start_ssl_server(app: app, server_opts: { continue_callback: cb, min_threads: 1, max_threads: 2 })

    skt = new_socket(host: HOST4, ctx: new_ctx)
    skt << "POST /continue HTTP/1.1\r\nHost: test.com\r\nExpect: 100-continue\r\nContent-Length: 1000\r\nConnection: close\r\n\r\n"

    resp = skt.read_response(timeout: 5)
    assert_includes resp.status, "417"
    assert_equal "rejected", resp.body
  end
end if ::Puma::HAS_SSL

class TestSSLResponseBackpressureAndClose < PumaTest
  parallelize_me!

  include TestPuma
  include TestPuma::PumaSocket
  include SSLBlackBoxHelper

  def setup
    @server = nil
    @binder = nil
  end

  def teardown
    stop_ssl_server
  end

  def read_slowly_with_small_buffer(skt, expected_bytesize)
    # Keep SO_RCVBUF above loopback MSS (64 KB on Linux, 16 KB on FreeBSD) so
    # TCP_CORK does not stall 200ms per segment, while staying well below the
    # 512 KB–2 MB responses so the initial pause forces write backpressure.
    skt.to_io.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 128 * 1024) rescue nil
    skt << "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"

    # Let the server fill the kernel send/recv buffers to force write backpressure.
    sleep 0.15

    hdrs, body = skt.read_response(timeout: 20, len: 16 * 1024).split("\r\n\r\n", 2)
    refute_nil body, "Expected HTTP headers + body, got: #{hdrs.inspect}"
    assert_equal expected_bytesize, body.bytesize if expected_bytesize
    [hdrs, body]
  end

  def test_slow_reader_large_single_string_response
    body_size = Puma::IS_OSX && TRUFFLE ? 512 * 1024 : 2 * 1024 * 1024
    payload = Random.new(101).bytes(body_size)
    app = ->(_env) { [200, { "content-type" => "application/octet-stream", "content-length" => body_size.to_s }, [payload]] }

    start_ssl_server(app: app, server_opts: { min_threads: 1, max_threads: 2 })

    skt = new_socket(host: HOST4, ctx: new_ctx)
    _, body = read_slowly_with_small_buffer(skt, body_size)

    assert_equal Digest::SHA256.hexdigest(payload), Digest::SHA256.hexdigest(body)
    assert_empty @log_writer.stderr.string
  end

  def test_slow_reader_multi_chunk_array_response
    chunks = Array.new(40) { |i| format("%08d", i) * 4_000 }
    payload = chunks.join
    app = ->(_env) { [200, { "content-type" => "text/plain", "content-length" => payload.bytesize.to_s }, chunks] }

    start_ssl_server(app: app, server_opts: { min_threads: 1, max_threads: 2 })

    skt = new_socket(host: HOST4, ctx: new_ctx)
    _, body = read_slowly_with_small_buffer(skt, payload.bytesize)

    assert_equal Digest::SHA256.hexdigest(payload), Digest::SHA256.hexdigest(body)
    assert_empty @log_writer.stderr.string
  end

  def test_slow_reader_chunked_streaming_response
    chunks = Array.new(30) { |i| format("%08d", i) * 4_000 }
    expected = chunks.join
    stream_class = Class.new do
      def initialize(parts)
        @parts = parts
      end

      def each(&block)
        @parts.each(&block)
      end
    end

    app = ->(_env) { [200, { "content-type" => "text/plain" }, stream_class.new(chunks)] }
    start_ssl_server(app: app, server_opts: { min_threads: 1, max_threads: 2 })

    skt = new_socket(host: HOST4, ctx: new_ctx)
    hdrs, raw_body = read_slowly_with_small_buffer(skt, nil)

    assert_match(/transfer-encoding:\s*chunked/i, hdrs)
    assert raw_body.end_with?("\r\n0\r\n\r\n")
    decoded = decode_chunked(raw_body)
    assert_equal Digest::SHA256.hexdigest(expected), Digest::SHA256.hexdigest(decoded)
    assert_empty @log_writer.stderr.string
  end

  def test_slow_reader_large_file_body_response
    body_size = 512 * 1024 + 17
    payload = Random.new(202).bytes(body_size)
    tmp = Tempfile.create("puma_ssl_file_body")
    tmp.binmode
    tmp.write(payload)
    tmp.flush

    app = lambda do |_env|
      f = File.open(tmp.path, "rb")
      [200, { "content-type" => "application/octet-stream", "content-length" => body_size.to_s }, f]
    end

    start_ssl_server(app: app, server_opts: { min_threads: 1, max_threads: 2 })

    skt = new_socket(host: HOST4, ctx: new_ctx)
    _, body = read_slowly_with_small_buffer(skt, body_size)

    assert_equal Digest::SHA256.hexdigest(payload), Digest::SHA256.hexdigest(body)
    assert_empty @log_writer.stderr.string
  ensure
    if tmp
      tmp.close
      File.unlink(tmp.path) rescue nil
    end
  end

  def test_early_hints_over_ssl
    app = lambda do |env|
      env["rack.early_hints"].call("link" => "</style.css>; rel=preload; as=style")
      [200, { "content-type" => "text/plain" }, ["final"]]
    end

    start_ssl_server(app: app, server_opts: { early_hints: true, min_threads: 1, max_threads: 2 })

    skt = new_socket(host: HOST4, ctx: new_ctx)
    skt << "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"

    raw = +""
    Timeout.timeout(5) do
      loop { raw << skt.readpartial(4096) }
    rescue EOFError
    end

    assert_includes raw, "HTTP/1.1 103 Early Hints\r\nlink: </style.css>; rel=preload; as=style\r\n\r\n"
    assert_includes raw, "HTTP/1.1 200 OK"
    assert raw.end_with?("final")
  end

  def test_stopped_reader_mid_response_does_not_block_close
    body_size = 8 * 1024 * 1024
    payload = "x" * body_size
    app = ->(_env) { [200, { "content-type" => "application/octet-stream", "content-length" => body_size.to_s }, [payload]] }

    start_ssl_server(app: app, server_opts: { min_threads: 1, max_threads: 2 })

    stalled = new_socket(host: HOST4, ctx: new_ctx)
    stalled.to_io.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 8 * 1024) rescue nil
    stalled << "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"

    # Let the server fill the send buffer and stall on the unresponsive reader.
    sleep 0.15

    # Another healthy connection must still be served while the stalled one is blocked on write.
    healthy = new_socket(host: HOST4, ctx: new_ctx)
    healthy << "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n"
    chunk = Timeout.timeout(5) { healthy.readpartial(4096) }
    assert_includes chunk, "HTTP/1.1 200 OK"
    healthy.close

    # Abruptly closing the stalled reader must let the server tear down promptly without blocking.
    stalled.to_io.close
    Timeout.timeout(5) { stop_ssl_server }
  end

  private

  def decode_chunked(str)
    out = +""
    pos = 0
    loop do
      line_end = str.index("\r\n", pos)
      flunk "Malformed chunked body" unless line_end
      size = str[pos...line_end].to_i(16)
      pos = line_end + 2
      break if size == 0

      out << str.byteslice(pos, size)
      pos += size + 2
    end
    out
  end
end if ::Puma::HAS_SSL

# Not parallelized so sibling test threads do not alter process FD counts.
class TestSSLFileDescriptorHygiene < PumaTest
  include TestPuma
  include TestPuma::PumaSocket
  include SSLBlackBoxHelper

  def setup
    @server = nil
    @binder = nil
  end

  def teardown
    stop_ssl_server
  end

  def test_abrupt_client_disconnects_do_not_block_or_leak_fds
    skip_if :windows, :jruby

    start_ssl_server(server_opts: { first_data_timeout: 2, min_threads: 1, max_threads: 2 })

    # Warm up so thread pool / reactor FDs are already allocated.
    assert_equal "https", send_http_read_resp_body(
      "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
      host: HOST4,
      ctx: new_ctx
    )
    wait_until("warmup request to finish") { @server.stats[:busy_threads].zero? }

    baseline_fds = open_fd_count
    skip "Cannot inspect open FDs on this platform" unless baseline_fds

    20.times do |i|
      case i % 4
      when 0
        # Pre-handshake abrupt close
        tcp = TCPSocket.new(HOST4, @bind_port)
        tcp.close
      when 1
        # Mid-handshake partial ClientHello then abrupt close
        tcp = TCPSocket.new(HOST4, @bind_port)
        tcp.syswrite("\x16\x03\x01\x00\x80".b)
        tcp.close
      when 2
        # Mid-body close
        tcp = TCPSocket.new(HOST4, @bind_port)
        ssl = OpenSSL::SSL::SSLSocket.new(tcp, new_ctx)
        ssl.sync_close = true
        ssl.connect
        ssl.syswrite("POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length: 1000\r\n\r\npart")
        ssl.to_io.close
      when 3
        # Normal request + close
        tcp = TCPSocket.new(HOST4, @bind_port)
        ssl = OpenSSL::SSL::SSLSocket.new(tcp, new_ctx)
        ssl.sync_close = true
        ssl.connect
        ssl.syswrite("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        ssl.read
        ssl.close
      end
    end

    # Ensure server is still healthy and give closed connections time to settle.
    assert_equal "https", send_http_read_resp_body(
      "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
      host: HOST4,
      ctx: new_ctx
    )

    settled = poll_until(timeout: 5) do
      GC.start
      (open_fd_count - baseline_fds) <= 4
    end

    final_fds = open_fd_count
    assert settled, "Possible FD leak after SSL disconnects: baseline=#{baseline_fds}, final=#{final_fds}"
  end
end if ::Puma::HAS_SSL

class TestSSLHijack < PumaTest
  parallelize_me!

  include TestPuma
  include TestPuma::PumaSocket
  include SSLBlackBoxHelper

  def setup
    @server = nil
    @binder = nil
  end

  def teardown
    stop_ssl_server
  end

  def test_full_hijack_bidirectional_over_ssl
    body_closed = Queue.new
    app = lambda do |env|
      io = env["rack.hijack"].call
      io.syswrite("Server ready")
      io.to_io.wait_readable(5)
      msg = io.readpartial(256)
      io.write("echo:#{msg}")
      io.flush
      io.close
      body = ::Rack::BodyProxy.new([]) { body_closed << true }
      [200, {}, body]
    end

    start_ssl_server(app: app, server_opts: { min_threads: 1, max_threads: 2 })

    sock = send_http(GET_11, host: HOST4, ctx: new_ctx)
    assert_equal "Server ready", sock.readpartial(256)

    sock.syswrite("hello hijack")
    assert_equal "echo:hello hijack", sock.readpartial(256)
    assert Timeout.timeout(5) { body_closed.pop }, "Response body must be closed after full hijack"
  end

  def test_partial_hijack_101_websocket_style_over_ssl
    headers = {
      "Upgrade" => "websocket",
      "Connection" => "Upgrade",
      "Sec-WebSocket-Accept" => "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
    }

    hijack_body = lambda do |io|
      io.to_io.wait_readable(5)
      data = io.readpartial(256)
      io.write_nonblock("ws:#{data}")
      io.flush
      io.close
    end

    start_ssl_server(
      app: ->(_env) { [101, headers, hijack_body] },
      server_opts: { min_threads: 1, max_threads: 2 }
    )

    sock = send_http(GET_11, host: HOST4, ctx: new_ctx)
    resp = sock.read_response(timeout: 5)
    assert_includes resp.status, "101"
    assert_includes resp.headers, "connection: Upgrade"

    sock.syswrite("frame1")
    assert_equal "ws:frame1", sock.readpartial(256)
  end

  def test_partial_hijack_header_lambda_over_ssl
    hijack_lambda = lambda do |io|
      io.write("streamed-hijack")
      io.flush
      io.close
    end

    start_ssl_server(
      app: ->(_env) { [200, { "content-type" => "text/plain", "rack.hijack" => hijack_lambda }, nil] },
      server_opts: { min_threads: 1, max_threads: 2 }
    )

    resp = send_http_read_response(GET_11, host: HOST4, ctx: new_ctx, timeout: 5)
    assert_includes resp.status, "200"
    assert_equal "streamed-hijack", resp.body
  end

  def test_streaming_body_chained_append_over_ssl
    app = ->(_env) { [200, { "content-type" => "text/plain" }, ->(io) { io << "hello" << " world"; io.close }] }
    start_ssl_server(app: app)

    skt = send_http(GET_11, host: HOST4, ctx: new_ctx)
    raw = Timeout.timeout(5) { skt.read }
    headers, body = raw.split("\r\n\r\n", 2)
    assert_includes headers, "200 OK"
    assert_equal "hello world", body
  end
end if ::Puma::HAS_SSL

class TestSSLConfigAndErrors < PumaTest
  parallelize_me!

  include TestPuma
  include TestPuma::PumaSocket
  include SSLBlackBoxHelper

  def setup
    @server = nil
    @binder = nil
  end

  def teardown
    stop_ssl_server
  end

  def test_verify_mode_none_ignores_client_cert_and_peercert_is_nil
    app = ->(env) { [200, {}, [env["puma.peercert"].nil? ? "nil" : "present"]] }
    start_ssl_server(app: app, client_certs: true, ssl_opts: { verify_mode: "none" })

    body = send_http_read_resp_body(host: HOST4, ctx: client_cert_ctx(verify_mode: OpenSSL::SSL::VERIFY_NONE))
    assert_equal "nil", body
  end

  def test_verify_mode_peer_allows_missing_accepts_valid_and_rejects_invalid_cert
    app = ->(env) { [200, {}, [env["puma.peercert"] ? env["puma.peercert"].subject.to_s : "no-cert"]] }
    start_ssl_server(
      app: app,
      client_certs: true,
      ssl_opts: { verify_mode: "peer" },
      server_opts: { min_threads: 1, max_threads: 2 }
    )

    # 1. Missing client cert is allowed under verify_mode: peer
    assert_equal "no-cert", send_http_read_resp_body(host: HOST4, ctx: new_ctx)

    # 2. Valid client cert is verified and exposed in env['puma.peercert']
    assert_equal "/DC=net/DC=puma/CN=localhost", send_http_read_resp_body(host: HOST4, ctx: client_cert_ctx)

    # 3. Expired client cert is rejected and logged with peer cert subject
    assert_raises(OpenSSL::SSL::SSLError, EOFError, IOError, Errno::ECONNABORTED, Errno::ECONNRESET) do
      send_http_read_resp_body(host: HOST4, ctx: client_cert_ctx(cert_name: "client_expired"))
    end

    assert poll_until(timeout: 5) { @log_writer.stderr.string.include?("SSL error") },
      "Expected SSL error in stderr, got: #{@log_writer.stderr.string.inspect}"
    assert_includes @log_writer.stderr.string, "/DC=net/DC=puma/CN=localhost"
  end

  def test_verification_flags_no_check_time_accepts_expired_client_cert
    skip_if :jruby

    app = ->(env) { [200, {}, [env["puma.peercert"]&.subject.to_s]] }

    # Without NO_CHECK_TIME, expired client cert must fail.
    start_ssl_server(app: app, client_certs: true, ssl_opts: { verify_mode: "force_peer" })
    assert_raises(OpenSSL::SSL::SSLError, EOFError, IOError, Errno::ECONNABORTED, Errno::ECONNRESET) do
      send_http_read_resp_body(host: HOST4, ctx: client_cert_ctx(cert_name: "client_expired"))
    end
    stop_ssl_server

    # With NO_CHECK_TIME, the same expired client cert must succeed.
    start_ssl_server(
      app: app,
      client_certs: true,
      ssl_opts: { verify_mode: "force_peer", verification_flags: ["NO_CHECK_TIME"] }
    )
    body = send_http_read_resp_body(host: HOST4, ctx: client_cert_ctx(cert_name: "client_expired"))
    assert_equal "/DC=net/DC=puma/CN=localhost", body
  end

  def test_ssl_cipher_filter_enforces_tls1_2_cipher_and_rejects_mismatch
    skip_if :jruby

    target_cipher = "ECDHE-RSA-AES128-GCM-SHA256"
    other_cipher = "ECDHE-RSA-AES256-GCM-SHA384"

    start_ssl_server(ssl_opts: { ssl_cipher_filter: target_cipher })

    matching_ctx = new_ctx do |c|
      c.verify_mode = OpenSSL::SSL::VERIFY_NONE
      c.max_version = :TLS1_2
      c.min_version = :TLS1_2
      c.ciphers = target_cipher
    end
    skt = send_http(GET_11, host: HOST4, ctx: matching_ctx)
    assert_equal target_cipher, skt.cipher[0]
    assert_equal "https", skt.read_response.body

    disjoint_ctx = new_ctx do |c|
      c.verify_mode = OpenSSL::SSL::VERIFY_NONE
      c.max_version = :TLS1_2
      c.min_version = :TLS1_2
      c.ciphers = other_cipher
    end
    assert_raises(OpenSSL::SSL::SSLError, EOFError, IOError, Errno::ECONNABORTED, Errno::ECONNRESET) do
      send_http_read_response(host: HOST4, ctx: disjoint_ctx)
    end
  end

  def test_ssl_cipher_filter_bang_all_allows_tls1_3_only
    skip_if :jruby
    skip "TLS 1.3 unavailable" unless OpenSSL::SSL.const_defined?(:TLS1_3_VERSION)

    start_ssl_server(ssl_opts: { ssl_cipher_filter: "!ALL" })

    tls12_ctx = new_ctx do |c|
      c.verify_mode = OpenSSL::SSL::VERIFY_NONE
      c.max_version = :TLS1_2
    end
    assert_raises(OpenSSL::SSL::SSLError, EOFError, IOError, Errno::ECONNABORTED, Errno::ECONNRESET) do
      send_http_read_response(host: HOST4, ctx: tls12_ctx)
    end

    tls13_ctx = new_ctx do |c|
      c.verify_mode = OpenSSL::SSL::VERIFY_NONE
      c.min_version = :TLS1_3
    end
    assert_equal "https", send_http_read_resp_body(host: HOST4, ctx: tls13_ctx)
  end

  def test_ssl_server_cipher_preference_wins_in_tls1_2
    skip_if :jruby

    preferred = "ECDHE-RSA-AES128-GCM-SHA256"
    secondary = "ECDHE-RSA-AES256-GCM-SHA384"

    start_ssl_server(ssl_opts: { ssl_cipher_filter: "#{preferred}:#{secondary}" })

    # Client prefers secondary first, but server has SSL_OP_CIPHER_SERVER_PREFERENCE.
    client_ctx = new_ctx do |c|
      c.verify_mode = OpenSSL::SSL::VERIFY_NONE
      c.min_version = :TLS1_2
      c.max_version = :TLS1_2
      c.ciphers = "#{secondary}:#{preferred}"
    end

    skt = send_http(GET_11, host: HOST4, ctx: client_ctx)
    assert_equal preferred, skt.cipher[0]
    assert_equal "https", skt.read_response.body
  end

  def test_ssl_groups_enforces_group_and_rejects_mismatch
    skip_if :jruby
    skip "OpenSSL::SSL::SSLContext#groups= unavailable" unless OpenSSL::SSL::SSLContext.method_defined?(:groups=)

    start_ssl_server(ssl_opts: { ssl_groups: ["prime256v1"] })

    matching_ctx = new_ctx do |c|
      c.verify_mode = OpenSSL::SSL::VERIFY_NONE
      c.groups = "prime256v1"
    end
    assert_equal "https", send_http_read_resp_body(host: HOST4, ctx: matching_ctx)

    disjoint_ctx = new_ctx do |c|
      c.verify_mode = OpenSSL::SSL::VERIFY_NONE
      c.groups = "X25519"
    end
    assert_raises(OpenSSL::SSL::SSLError, EOFError, IOError, Errno::ECONNABORTED, Errno::ECONNRESET) do
      send_http_read_response(host: HOST4, ctx: disjoint_ctx)
    end
  end

  def test_ssl_groups_post_quantum_x25519mlkem768
    skip_if :jruby
    skip "OpenSSL::SSL::SSLContext#groups= unavailable" unless OpenSSL::SSL::SSLContext.method_defined?(:groups=)

    minissl_ver = Puma::MiniSSL::OPENSSL_LIBRARY_VERSION[/\AOpenSSL (\d+\.\d+\.\d+)/, 1]
    if minissl_ver && Gem::Version.new(minissl_ver) < Gem::Version.new("3.5.0")
      skip "X25519MLKEM768 requires OpenSSL >= 3.5 for Puma::MiniSSL (got #{Puma::MiniSSL::OPENSSL_LIBRARY_VERSION})"
    end

    begin
      probe = OpenSSL::SSL::SSLContext.new
      probe.groups = "X25519MLKEM768"
    rescue OpenSSL::SSL::SSLError
      skip "X25519MLKEM768 not supported by this OpenSSL build"
    end

    start_ssl_server(ssl_opts: { ssl_groups: "X25519MLKEM768" })

    pqc_ctx = new_ctx do |c|
      c.verify_mode = OpenSSL::SSL::VERIFY_NONE
      c.min_version = :TLS1_3
      c.groups = "X25519MLKEM768"
    end
    assert_equal "https", send_http_read_resp_body(host: HOST4, ctx: pqc_ctx)

    classical_ctx = new_ctx do |c|
      c.verify_mode = OpenSSL::SSL::VERIFY_NONE
      c.min_version = :TLS1_3
      c.groups = "X25519"
    end
    assert_raises(OpenSSL::SSL::SSLError, EOFError, IOError, Errno::ECONNABORTED, Errno::ECONNRESET) do
      send_http_read_response(host: HOST4, ctx: classical_ctx)
    end
  end

  def test_tls_compression_is_disabled
    start_ssl_server

    skt = send_http(GET_11, host: HOST4, ctx: new_ctx)
    assert_equal "https", skt.read_response.body
    if skt.respond_to?(:compression)
      assert_nil skt.compression
    end
  end

  def test_ssl_error_calls_lowlevel_error_handler_logs_ssl_error_and_writes_no_http_500
    lowlevel_errors = Queue.new
    lowlevel_handler = ->(err, env) { lowlevel_errors << [err, env]; [500, {}, ["LOWLEVEL_500_BODY"]] }

    start_ssl_server(
      client_certs: true,
      ssl_opts: { verify_mode: "force_peer" },
      server_opts: { lowlevel_error_handler: lowlevel_handler, min_threads: 1, max_threads: 2 }
    )

    assert_raises(OpenSSL::SSL::SSLError, EOFError, IOError, Errno::ECONNABORTED, Errno::ECONNRESET) do
      send_http_read_response(host: HOST4, ctx: client_cert_ctx(cert_name: "client_expired"))
    end

    err, env = Timeout.timeout(5) { lowlevel_errors.pop }
    assert_kind_of StandardError, err
    assert_equal "https", env["HTTPS"]

    assert poll_until(timeout: 5) { @log_writer.stderr.string.include?("SSL error") }
    stderr = @log_writer.stderr.string
    assert_includes stderr, "SSL error, peer:"
    assert_includes stderr, "peer cert: /DC=net/DC=puma/CN=localhost"
    refute_includes stderr, "Unknown error"
    refute_includes stderr, "HTTP parse error"

    # Also verify plaintext HTTP sent to the SSL port never receives a plaintext HTTP/1.1 500.
    raw = new_socket(host: HOST4)
    raw.syswrite("GET / HTTP/1.1\r\nHost: test.com\r\n\r\n")
    received = +""
    begin
      Timeout.timeout(3) do
        while raw.wait_readable(1)
          chunk = raw.read_nonblock(1024, exception: false)
          break if chunk.nil?
          next if chunk == :wait_readable

          received << chunk
        end
      end
    rescue EOFError, IOError, SystemCallError, Timeout::Error
    end
    refute_includes received, "HTTP/1.1 500"
    refute_includes received, "LOWLEVEL_500_BODY"
  end

  def test_mismatched_cert_pem_and_key_pem_fail_without_leaking_private_key
    skip_if :jruby

    err = assert_raises(StandardError) do
      start_ssl_server(
        ssl_opts: {
          cert: nil,
          key: nil,
          cert_pem: File.read(File.join(CLIENT_CERT_DIR, "server.crt")),
          key_pem: File.read(File.join(SSL_DIR, "puma_keypair.pem"))
        }
      )
    end

    refute_includes err.message, "PRIVATE KEY"
  end

  def test_mixed_tcp_and_ssl_listeners
    app = ->(env) { [200, { "content-type" => "text/plain" }, [env["rack.url_scheme"]]] }
    opts = default_ssl_opts

    @log_writer = Puma::LogWriter.strings
    config = Puma::Configuration.new do |c|
      c.bind "tcp://#{HOST4}:0"
      c.ssl_bind HOST4, 0, opts
    end
    config.clamp

    @binder = Puma::Binder.new(@log_writer, config.options)
    @binder.parse(config.options[:binds], @log_writer)

    @server = Puma::Server.new(app, nil, log_writer: @log_writer, min_threads: 1, max_threads: 2)
    @server.inherit_binder(@binder)
    tcp_port, ssl_port = @server.connected_ports
    @server.run

    assert_equal "http", send_http_read_resp_body(host: HOST4, port: tcp_port)
    assert_equal "https", send_http_read_resp_body(host: HOST4, port: ssl_port, ctx: new_ctx)
  end

  def test_wrong_key_password_command_fails_without_leaking_password
    skip_if :jruby

    secret = "super_wrong_secret_98765"
    script = Tempfile.create(%w[wrong_pw .rb])
    script.write("puts #{secret.inspect}\n")
    script.close

    err = assert_raises(StandardError) do
      start_ssl_server(
        ssl_opts: {
          cert: File.join(SSL_DIR, "cert_puma.pem"),
          key: File.join(SSL_DIR, "encrypted_puma_keypair.pem"),
          key_password_command: "\"#{RbConfig.ruby}\" \"#{script.path}\""
        }
      )
    end

    refute_includes err.message, secret
    refute_includes err.message, "PRIVATE KEY"
  ensure
    File.unlink(script.path) if script && File.exist?(script.path)
  end

  def test_failing_key_password_command_raises_error
    skip_if :jruby

    script = Tempfile.create(%w[fail_pw .rb])
    script.write("STDERR.puts 'boom'; exit 2\n")
    script.close

    err = assert_raises(StandardError) do
      start_ssl_server(
        ssl_opts: {
          cert: File.join(SSL_DIR, "cert_puma.pem"),
          key: File.join(SSL_DIR, "encrypted_puma_keypair.pem"),
          key_password_command: "\"#{RbConfig.ruby}\" \"#{script.path}\""
        }
      )
    end

    assert_match(/Key password failed|exit/, err.message)
  ensure
    File.unlink(script.path) if script && File.exist?(script.path)
  end
end if ::Puma::HAS_SSL
