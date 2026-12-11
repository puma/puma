# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/integration"

if ::Puma::HAS_SSL
  require "open3"
  require "openssl"
  require "socket"
  require_relative "helpers/test_puma/puma_socket"
end

class TestIntegrationSSLLifecycle < TestIntegration
  parallelize_me!

  include TestPuma::PumaSocket

  SSL_DIR = File.expand_path("ssl", __dir__)

  def workers
    2
  end

  def ssl_bind_config(port: bind_port, extra_opts: nil)
    extra = extra_opts ? ",\n          #{extra_opts}" : ""
    if ::Puma.jruby?
      <<~RUBY
        ssl_bind '#{HOST}', '#{port}', {
          keystore: '#{SSL_DIR}/keystore.jks',
          keystore_pass: 'jruby_puma',
          verify_mode: 'none'#{extra}
        }
      RUBY
    else
      <<~RUBY
        ssl_bind '#{HOST}', '#{port}', {
          cert: '#{SSL_DIR}/cert_puma.pem',
          key: '#{SSL_DIR}/puma_keypair.pem',
          verify_mode: 'none'#{extra}
        }
      RUBY
    end
  end

  def test_cluster_mode_ssl_concurrent_requests
    skip_unless :fork

    config = <<~RUBY
      workers #{workers}
      threads 1, 4
      preload_app!
      #{ssl_bind_config}
      #{set_pumactl_config}

      app do |env|
        sleep 0.02
        [200, { 'content-type' => 'text/plain' }, ["\#{env['rack.url_scheme']}:\#{Process.pid}"]]
      end
    RUBY

    cli_server "", config: config, no_bind: true

    threads = Array.new(8) do
      Thread.new do
        send_http_read_resp_body(
          "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
          host: HOST,
          port: bind_port,
          ctx: new_ctx,
          timeout: 10
        )
      end
    end

    responses = threads.map(&:value)
    assert_equal 8, responses.size
    responses.each { |resp| assert_match(/\Ahttps:\d+\z/, resp) }
  end

  def test_cluster_mode_ssl_usr2_hot_restart
    skip_unless :fork
    skip_unless_signal_exist? :USR2

    config = <<~RUBY
      workers #{workers}
      threads 1, 2
      #{ssl_bind_config}

      app do |env|
        [200, { 'content-type' => 'text/plain' }, ["\#{env['rack.url_scheme']}:\#{Process.pid}"]]
      end
    RUBY

    cli_server "", config: config, no_bind: true
    old_worker_pids = get_worker_pids(0, workers)

    before = send_http_read_resp_body(
      "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
      host: HOST,
      port: bind_port,
      ctx: new_ctx,
      timeout: 10
    )
    assert_match(/\Ahttps:\d+\z/, before)

    Process.kill :USR2, @pid
    wait_for_server_to_include "Restarting", timeout: STOP_TIMEOUT
    wait_for_server_to_boot
    assert_includes @server_log, "Inherited ssl://"
    new_worker_pids = get_worker_pids(0, workers)

    refute_equal old_worker_pids.sort, new_worker_pids.sort

    after = send_http_read_resp_body(
      "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
      host: HOST,
      port: bind_port,
      ctx: new_ctx,
      timeout: 10
    )
    assert_match(/\Ahttps:\d+\z/, after)
    assert_includes new_worker_pids, after.split(":").last.to_i
  end

  def test_cluster_mode_ssl_phased_restart
    skip_unless :fork
    skip_unless_signal_exist? :USR1

    config = <<~RUBY
      workers #{workers}
      threads 1, 2
      preload_app! false
      #{ssl_bind_config}

      app do |env|
        [200, { 'content-type' => 'text/plain' }, ["\#{env['rack.url_scheme']}:\#{Process.pid}"]]
      end
    RUBY

    cli_server "", config: config, no_bind: true
    old_worker_pids = get_worker_pids(0, workers)

    before = send_http_read_resp_body(
      "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
      host: HOST,
      port: bind_port,
      ctx: new_ctx,
      timeout: 10
    )
    assert_includes old_worker_pids, before.split(":").last.to_i

    Process.kill :USR1, @pid
    new_worker_pids = get_worker_pids(1, workers, timeout: STOP_TIMEOUT)
    refute_equal old_worker_pids.sort, new_worker_pids.sort

    after = send_http_read_resp_body(
      "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
      host: HOST,
      port: bind_port,
      ctx: new_ctx,
      timeout: 10
    )
    assert_includes new_worker_pids, after.split(":").last.to_i
  end

  def test_single_mode_ssl_usr2_hot_restart
    skip_unless_signal_exist? :USR2
    skip_if :jruby

    config = <<~RUBY
      threads 1, 2
      #{ssl_bind_config}

      app do |env|
        [200, { 'content-type' => 'text/plain' }, ["\#{env['rack.url_scheme']}:\#{Process.pid}"]]
      end
    RUBY

    cli_server "", config: config, no_bind: true

    before = send_http_read_resp_body(
      "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
      host: HOST,
      port: bind_port,
      ctx: new_ctx,
      timeout: 10
    )
    assert_match(/\Ahttps:\d+\z/, before)

    Process.kill :USR2, @pid
    wait_for_server_to_include "Restarting", timeout: STOP_TIMEOUT
    wait_for_server_to_boot
    assert_includes @server_log, "Inherited ssl://"

    after = send_http_read_resp_body(
      "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
      host: HOST,
      port: bind_port,
      ctx: new_ctx,
      timeout: 10
    )
    assert_match(/\Ahttps:\d+\z/, after)
  end

  def test_ssl_socket_activation
    skip_if :windows, :jruby

    activated_tcp = TCPServer.new(HOST, 0)
    @bind_port = activated_tcp.addr[1]

    config = <<~RUBY
      threads 1, 2
      #{ssl_bind_config(port: @bind_port)}

      app do |env|
        [200, { 'content-type' => 'text/plain' }, [env['rack.url_scheme']]]
      end
    RUBY

    @config_file = Tempfile.create(%w[ssl_activation .rb])
    @config_file.syswrite(config)
    @config_file.close

    # exec preserves the PID and fd 3, without booting a second Ruby VM just
    # to set LISTEN_PID within the server startup deadline.
    @server = IO.popen(
      [{ "LISTEN_FDS" => "1" }, "sh", "-c", 'export LISTEN_PID=$$; exec "$@"',
       "sh", Gem.ruby, "-Ilib", "bin/puma", "-C", @config_file.path, 3 => activated_tcp],
      "r"
    )
    @pid = @server.pid
    activated_tcp.close
    activated_tcp = nil

    wait_for_server_to_boot
    assert_includes @server_log, "Activated ssl://"

    body = send_http_read_resp_body(
      "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
      host: HOST,
      port: @bind_port,
      ctx: new_ctx,
      timeout: 10
    )
    assert_equal "https", body
  ensure
    activated_tcp&.close unless activated_tcp&.closed?
  end

  def test_external_curl_tls1_2_keepalive_and_post
    skip_if :windows

    config = <<~RUBY
      threads 1, 2
      #{ssl_bind_config}
      #{set_pumactl_config}

      app do |env|
        body = env['rack.input'].read
        [200, { 'content-type' => 'text/plain' }, ["\#{env['REQUEST_METHOD']}:\#{env['PATH_INFO']}:\#{body}"]]
      end
    RUBY

    cli_server "", config: config, no_bind: true

    url_base = "https://#{HOST}:#{bind_port}"

    # Two GET requests over a single TLS 1.2 keep-alive connection.
    out, err, status = Open3.capture3(
      "curl", "-sS", "-k", "--http1.1", "--tlsv1.2", "--tls-max", "1.2",
      "-w", "|connects=%{num_connects}",
      "#{url_base}/one", "#{url_base}/two"
    )
    assert status.success?, "curl TLS 1.2 keep-alive failed: #{err}"
    assert_equal "GET:/one:|connects=1GET:/two:|connects=0", out

    # POST with body over default (TLS 1.3 when available) connection.
    post_payload = "curl-ssl-payload-" * 200
    out, err, status = Open3.capture3(
      "curl", "-sS", "-k", "--http1.1",
      "-X", "POST", "--data-binary", post_payload,
      "#{url_base}/submit"
    )
    assert status.success?, "curl HTTPS POST failed: #{err}"
    assert_equal "POST:/submit:#{post_payload}", out
  rescue Errno::ENOENT
    skip "curl not available on PATH"
  end

  def test_ssl_session_reuse_before_timeout
    assert tls1_2_session_reused?(timeout: 60), "Expected TLS 1.2 session to be reused before timeout"
  end

  def test_ssl_session_reuse_timeout_expires_tls1_2_session
    refute tls1_2_session_reused?(timeout: 1, wait_for_expiry: true), "Expected TLS 1.2 session to expire"
  end

  def tls1_2_session_reused?(timeout:, wait_for_expiry: false)
    skip_if :jruby

    config = <<~RUBY
      threads 1, 2
      #{ssl_bind_config(extra_opts: "reuse: { size: 100, timeout: #{timeout} }")}
      #{set_pumactl_config}

      app do |env|
        [200, { 'content-type' => 'text/plain' }, [env['rack.url_scheme']]]
      end
    RUBY

    cli_server "", config: config, no_bind: true

    make_client = lambda do
      ctx = OpenSSL::SSL::SSLContext.new
      ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
      ctx.min_version = :TLS1_2
      ctx.max_version = :TLS1_2
      ctx.session_cache_mode = OpenSSL::SSL::SSLContext::SESSION_CACHE_CLIENT
      skt = OpenSSL::SSL::SSLSocket.new(TCPSocket.new(HOST, bind_port), ctx)
      skt.sync_close = true
      skt
    end

    skt1 = make_client.call
    @ios_to_close << skt1
    skt1.connect
    skt1.syswrite("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
    assert_includes skt1.read, "https"
    session = skt1.session
    skt1.close

    # OpenSSL compares integer seconds and expires a session when its age is
    # strictly greater than the timeout. Only the expiry case needs to wait.
    sleep(timeout + 1) if wait_for_expiry

    skt2 = make_client.call
    @ios_to_close << skt2
    skt2.session = session
    skt2.connect
    skt2.syswrite("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
    assert_includes skt2.read, "https"
    skt2.session_reused?
  end
end if ::Puma::HAS_SSL
