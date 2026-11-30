# frozen_string_literal: true

require_relative 'helper'
require_relative "helpers/integration"

if ::Puma::HAS_SSL # don't load any files if no ssl support
  require "net/http"
  require "openssl"
  require_relative "helpers/test_puma/puma_socket"
end

# These tests are used to verify that Puma works with SSL sockets.  Only
# integration tests isolate the server from the test environment, so there
# should be a few SSL tests.
#
# For instance, since other tests make use of 'client' SSLSockets created by
# net/http, OpenSSL is loaded in the CI process.  By shelling out with IO.popen,
# the server process isn't affected by whatever is loaded in the CI process.

class TestIntegrationSSL < TestIntegration
  parallelize_me!

  LOCALHOST = ENV.fetch 'PUMA_CI_DFLT_HOST', 'localhost'

  include TestPuma::PumaSocket

  def with_server(config)
    cli_server "-t1:1", config: config, no_bind: true

    http = Net::HTTP.new HOST, bind_port
    http.use_ssl = true
    http.verify_mode = OpenSSL::SSL::VERIFY_NONE

    yield http
  end

  def test_ssl_run
    cert_path = File.expand_path 'ssl', __dir__

    config = <<~CONFIG
      if ::Puma.jruby?
        keystore =  '#{cert_path}/keystore.jks'
        keystore_pass = 'jruby_puma'

        ssl_bind '#{HOST}', '#{bind_port}', {
          keystore: keystore,
          keystore_pass:  keystore_pass,
          verify_mode: 'none'
        }
      else
        key  = '#{cert_path}/puma_keypair.pem'
        cert = '#{cert_path}/cert_puma.pem'

        ssl_bind '#{HOST}', '#{bind_port}', {
          cert: cert,
          key:  key,
          verify_mode: 'none'
        }
      end

      #{set_pumactl_config}

      app do |env|
        [200, {}, [env['rack.url_scheme']]]
      end
    CONFIG

    with_server(config) do |http|
      body = nil
      http.start do
        req = Net::HTTP::Get.new '/', {}
        http.request(req) { |resp| body = resp.body }
      end
      assert_equal 'https', body
    end
  end

  # should use TLSv1.3 with OpenSSL 1.1 or later
  def test_verify_client_cert_roundtrip(tls1_2 = nil)
    cert_path = File.expand_path 'ssl/client_certs', __dir__
    bind_port

    cli_server "-t1:5 #{set_pumactl_args}", no_bind: true, config: <<~CONFIG
      if ::Puma::IS_JRUBY
        ssl_bind '#{LOCALHOST}', '#{@bind_port}', {
          keystore: '#{cert_path}/keystore.jks',
          keystore_pass: 'jruby_puma',
          verify_mode: 'force_peer'
        }
      else
        ssl_bind '#{LOCALHOST}', '#{@bind_port}', {
          cert: '#{cert_path}/server.crt',
          key:  '#{cert_path}/server.key',
          ca:   '#{cert_path}/ca.crt',
          verify_mode: 'force_peer'
        }
      end
      threads 1, 5

      app do |env|
        [200, {}, [env['puma.peercert'].to_s]]
      end
    CONFIG

    assert_client_cert_roundtrip cert_path, LOCALHOST, @bind_port, tls1_2
  end

  def test_verify_client_cert_roundtrip_tls1_2
    test_verify_client_cert_roundtrip true
  end

  def test_jruby_client_cert_with_programmatic_listener
    skip_unless :jruby

    cert_path = File.expand_path 'ssl/client_certs', __dir__
    script = <<~'RUBY'
      require 'puma'
      ctx = Puma::MiniSSL::Context.new
      ctx.keystore = File.join(ARGV.fetch(0), 'keystore.jks')
      ctx.keystore_pass = 'jruby_puma'
      ctx.verify_mode = Puma::MiniSSL::VERIFY_PEER | Puma::MiniSSL::VERIFY_FAIL_IF_NO_PEER_CERT
      app = ->(env) { [200, {}, [env.fetch('puma.peercert').to_pem]] }
      server = Puma::Server.new(app, nil, queue_requests: false)
      listener = server.add_ssl_listener('127.0.0.1', 0, ctx)
      server.run
      STDOUT.sync = true
      puts listener.addr[1]
      STDIN.gets
      server.stop(true)
    RUBY

    IO.popen([{ 'RUBYOPT' => nil }, Gem.ruby, '-Ilib', '-e', script, cert_path], 'r+') do |child|
      assert_client_cert_roundtrip cert_path, HOST, Integer(child.readline)
    ensure
      child.close_write
    end
  end

  def test_ssl_run_with_curl_client
    skip_if :windows

    require 'stringio'

    cert_path = File.expand_path 'ssl/client_certs', __dir__
    bind_port

    cli_server "-t1:1", no_bind: true, config: <<~CONFIG
      if ::Puma::IS_JRUBY
        ssl_bind '#{LOCALHOST}', '#{@bind_port}', {
          keystore: '#{cert_path}/keystore.jks',
          keystore_pass: 'jruby_puma',
          verify_mode: 'force_peer'
        }
      else
        ssl_bind '#{LOCALHOST}', '#{@bind_port}', {
          cert: '#{cert_path}/server.crt',
          key:  '#{cert_path}/server.key',
          ca:   '#{cert_path}/ca.crt',
          verify_mode: 'force_peer'
        }
      end

      app { |_| [200, { 'Content-Type' => 'text/plain' }, ["HELLO", ' ', "THERE"]] }
    CONFIG


    ca   = "#{cert_path}/ca.crt"
    cert = "#{cert_path}/client.crt"
    key  = "#{cert_path}/client.key"
    # NOTE: JRuby used to end up in a hang with TLS peer verification enabled
    # it's easier to reproduce using an external client such as CURL (using net/http client the bug isn't triggered)
    # also the "hang", being buffering related, seems to showcase better with TLS 1.2 than 1.3
    body = curl_and_get_response "https://#{LOCALHOST}:#{@bind_port}",
                                 args: "--cacert #{ca} --cert #{cert} --key #{key} --tlsv1.2 --tls-max 1.2"

    assert_equal 'HELLO THERE', body
  end

  def test_ssl_run_with_pem
    skip_if :jruby

    config = <<~CONFIG
      key_path  = '#{File.expand_path 'ssl/puma_keypair.pem', __dir__}'
      cert_path = '#{File.expand_path 'ssl/cert_puma.pem', __dir__}'

      ssl_bind '#{HOST}', '#{bind_port}', {
        cert_pem: File.read(cert_path),
        key_pem:  File.read(key_path),
        verify_mode: 'none'
      }

      #{set_pumactl_config}

      app do |env|
        [200, {}, [env['rack.url_scheme']]]
      end
    CONFIG

    with_server(config) do |http|
      body = nil
      http.start do
        req = Net::HTTP::Get.new '/', {}
        http.request(req) { |resp| body = resp.body }
      end
      assert_equal 'https', body
    end
  end

  def test_ssl_run_with_localhost_authority
    skip_if :jruby

    config = <<~CONFIG
      require 'localhost'
      ssl_bind '#{HOST}', '#{bind_port}'

      #{set_pumactl_config}

      app do |env|
        [200, {}, [env['rack.url_scheme']]]
      end
    CONFIG

    with_server(config) do |http|
      body = nil
      http.start do
        req = Net::HTTP::Get.new '/', {}
        http.request(req) { |resp| body = resp.body }
      end
      assert_equal 'https', body
    end
  end

  def test_ssl_run_with_encrypted_key
    skip_if :jruby

    cert_path = File.expand_path 'ssl', __dir__

    config = <<~CONFIG
      key_path  = '#{cert_path}/encrypted_puma_keypair.pem'
      cert_path = '#{cert_path}/cert_puma.pem'
      key_command = ::Puma::IS_WINDOWS ? 'echo hello world' :
        '#{cert_path}/key_password_command.sh'

      ssl_bind '#{HOST}', '#{bind_port}', {
        cert: cert_path,
        key: key_path,
        verify_mode: 'none',
        key_password_command: key_command
      }

      #{set_pumactl_config}

      app do |env|
        [200, {}, [env['rack.url_scheme']]]
      end
    CONFIG

    with_server(config) do |http|
      body = nil
      http.start do
        req = Net::HTTP::Get.new '/', {}
        http.request(req) { |resp| body = resp.body }
      end
      assert_equal 'https', body
    end
  end

  def test_ssl_run_with_encrypted_pem
    skip_if :jruby

    cert_path = File.expand_path 'ssl', __dir__

    config = <<~CONFIG
      key_path  = '#{cert_path}/encrypted_puma_keypair.pem'
      cert_path = '#{cert_path}/cert_puma.pem'
      key_command = ::Puma::IS_WINDOWS ? 'echo hello world' :
        '#{cert_path}/key_password_command.sh'

      ssl_bind '#{HOST}', '#{bind_port}', {
        cert_pem: File.read(cert_path),
        key_pem: File.read(key_path),
        verify_mode: 'none',
        key_password_command: key_command
      }

      #{set_pumactl_config}

      app do |env|
        [200, {}, [env['rack.url_scheme']]]
      end
    CONFIG

    with_server(config) do |http|
      body = nil
      http.start do
        req = Net::HTTP::Get.new '/', {}
        http.request(req) { |resp| body = resp.body }
      end
      assert_equal 'https', body
    end
  end

  private

  def assert_client_cert_roundtrip(cert_path, host, port, tls1_2 = false)
    client_cert = File.read "#{cert_path}/client.crt"
    ctx = new_ctx do |c|
      c.ca_file = "#{cert_path}/ca.crt"
      c.cert = OpenSSL::X509::Certificate.new client_cert
      c.key = OpenSSL::PKey::RSA.new File.read("#{cert_path}/client.key")
      c.verify_mode = OpenSSL::SSL::VERIFY_PEER
      c.max_version = :TLS1_2 if tls1_2
    end

    assert_equal client_cert, send_http_read_resp_body(host: host, port: port, ctx: ctx)
  end

  def curl_and_get_response(url, method: :get, args: nil); require 'open3'
    cmd = "curl -s -v --show-error #{args} -X #{method.to_s.upcase} -k #{url}"
    begin
      out, err, status = Open3.capture3(cmd)
    rescue Errno::ENOENT
      fail "curl not available, make sure curl binary is installed and available on $PATH"
    end

    if status.success?
      http_status = err.match(/< HTTP\/1.1 (.*?)/)[1] || '0' # < HTTP/1.1 200 OK\r\n
      if http_status.strip[0].to_i > 2
        warn out
        fail "#{cmd.inspect} unexpected response: #{http_status}\n\n#{err}"
      end
      return out
    else
      warn out
      fail "#{cmd.inspect} process failed: #{status}\n\n#{err}"
    end
  end

end if ::Puma::HAS_SSL
