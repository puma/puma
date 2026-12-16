require_relative "helper"

require "puma/minissl" if ::Puma::HAS_SSL

class TestMiniSSL < PumaTest

  if Puma.jruby?
    require "fileutils"
    require "socket"
    require "tmpdir"

    def test_raises_with_invalid_keystore_file
      ctx = Puma::MiniSSL::Context.new

      exception = assert_raises(ArgumentError) { ctx.keystore = "/no/such/keystore" }
      assert_equal("Keystore file '/no/such/keystore' does not exist", exception.message)
    end

    def test_raises_with_unreadable_keystore_file
      ctx = Puma::MiniSSL::Context.new

      File.stub(:exist?, true) do
        File.stub(:readable?, false) do
          exception = assert_raises(ArgumentError) { ctx.keystore = "/unreadable/keystore" }
          assert_equal("Keystore file '/unreadable/keystore' is not readable", exception.message)
        end
      end
    end

    def test_ssl_context_loads_keystore_once
      ssl = File.expand_path "ssl", __dir__
      Dir.mktmpdir do |dir|
        keystore = File.join(dir, "keystore.jks")
        FileUtils.cp "#{ssl}/keystore.jks", keystore

        ctx = Puma::MiniSSL::Context.new
        ctx.keystore = keystore
        ctx.keystore_pass = "jruby_puma"
        ctx.verify_mode = Puma::MiniSSL::VERIFY_NONE

        ssl_ctx = Puma::MiniSSL::SSLContext.new(ctx)
        File.delete(keystore)

        2.times do
          assert_instance_of Puma::MiniSSL::Engine, Puma::MiniSSL::Engine.server(ssl_ctx)
        end
      end
    end

    def test_ssl_context_loads_truststore_once
      cert_path = File.expand_path "ssl/client_certs", __dir__
      Dir.mktmpdir do |dir|
        keystore = File.join(dir, "server.p12")
        truststore = File.join(dir, "ca_store.p12")
        FileUtils.cp "#{cert_path}/server.p12", keystore
        FileUtils.cp "#{cert_path}/ca_store.p12", truststore

        ctx = Puma::MiniSSL::Context.new
        ctx.keystore = keystore
        ctx.keystore_type = "pkcs12"
        ctx.keystore_pass = "jruby_puma"
        ctx.truststore = truststore
        ctx.truststore_type = "pkcs12"
        ctx.truststore_pass = "jruby_puma"
        ctx.verify_mode = Puma::MiniSSL::VERIFY_PEER

        ssl_ctx = Puma::MiniSSL::SSLContext.new(ctx)
        File.delete(keystore, truststore)

        2.times do
          assert_instance_of Puma::MiniSSL::Engine, Puma::MiniSSL::Engine.server(ssl_ctx)
        end
      end
    end

    def test_server_accept_does_not_reload_keystore
      ssl = File.expand_path "ssl", __dir__
      Dir.mktmpdir do |dir|
        keystore = File.join(dir, "keystore.jks")
        FileUtils.cp "#{ssl}/keystore.jks", keystore

        ctx = Puma::MiniSSL::Context.new
        ctx.keystore = keystore
        ctx.keystore_pass = "jruby_puma"
        ctx.verify_mode = Puma::MiniSSL::VERIFY_NONE

        listener = TCPServer.new "127.0.0.1", 0
        server = Puma::MiniSSL::Server.new listener, ctx
        File.delete(keystore)

        2.times do
          client = TCPSocket.new "127.0.0.1", listener.addr[1]
          ssl_socket = server.accept
          assert_instance_of Puma::MiniSSL::Socket, ssl_socket
          ssl_socket.close
          client.close
        end
      ensure
        server&.close
      end
    end

    def test_engine_server_accepts_context_for_backwards_compatibility
      ctx = Puma::MiniSSL::Context.new
      ctx.keystore = File.expand_path "ssl/keystore.jks", __dir__
      ctx.keystore_pass = "jruby_puma"
      ctx.verify_mode = Puma::MiniSSL::VERIFY_NONE

      assert_instance_of Puma::MiniSSL::Engine, Puma::MiniSSL::Engine.server(ctx)
    end
  else
    def test_raises_with_invalid_key_file
      ctx = Puma::MiniSSL::Context.new

      exception = assert_raises(ArgumentError) { ctx.key = "/no/such/key" }
      assert_equal("Key file '/no/such/key' does not exist", exception.message)
    end

    def test_raises_with_unreadable_key_file
      ctx = Puma::MiniSSL::Context.new

      File.stub(:exist?, true) do
        File.stub(:readable?, false) do
          exception = assert_raises(ArgumentError) { ctx.key = "/unreadable/key" }
          assert_equal("Key file '/unreadable/key' is not readable", exception.message)
        end
      end
    end

    def test_raises_with_invalid_cert_file
      ctx = Puma::MiniSSL::Context.new

      exception = assert_raises(ArgumentError) { ctx.cert = "/no/such/cert" }
      assert_equal("Cert file '/no/such/cert' does not exist", exception.message)
    end

    def test_raises_with_unreadable_cert_file
      ctx = Puma::MiniSSL::Context.new

      File.stub(:exist?, true) do
        File.stub(:readable?, false) do
          exception = assert_raises(ArgumentError) { ctx.key = "/unreadable/cert" }
          assert_equal("Key file '/unreadable/cert' is not readable", exception.message)
        end
      end
    end

    def test_raises_with_invalid_key_pem
      ctx = Puma::MiniSSL::Context.new

      exception = assert_raises(ArgumentError) { ctx.key_pem = nil }
      assert_equal("'key_pem' is not a String", exception.message)
    end

    def test_raises_with_unreadable_ca_file
      ctx = Puma::MiniSSL::Context.new

      File.stub(:exist?, true) do
        File.stub(:readable?, false) do
          exception = assert_raises(ArgumentError) { ctx.ca = "/unreadable/cert" }
          assert_equal("ca file '/unreadable/cert' is not readable", exception.message)
        end
      end
    end

    def test_raises_with_invalid_cert_pem
      ctx = Puma::MiniSSL::Context.new

      exception = assert_raises(ArgumentError) { ctx.cert_pem = nil }
      assert_equal("'cert_pem' is not a String", exception.message)
    end

    def test_key_pem_error_does_not_include_the_key
      ssl = File.expand_path "ssl", __dir__
      ctx = Puma::MiniSSL::Context.new
      ctx.cert = "#{ssl}/client_certs/server.crt" # does not match the key below
      ctx.key_pem = File.read "#{ssl}/puma_keypair.pem"

      error = assert_raises(Puma::MiniSSL::SSLError) { Puma::MiniSSL::SSLContext.new ctx }
      assert_includes error.message, "key_pem"
      refute_includes error.message, "PRIVATE KEY"
    end

    def test_raises_with_invalid_key_password_command
      ctx = Puma::MiniSSL::Context.new
      ctx.key_password_command = '/unreadable/decrypt_command'

      assert_raises(Errno::ENOENT) { ctx.key_password }
    end

    def test_engine_read_raises_on_non_tls_bytes
      ctx = Puma::MiniSSL::Context.new
      ctx.key  = File.expand_path "ssl/puma_keypair.pem", __dir__
      ctx.cert = File.expand_path "ssl/cert_puma.pem", __dir__
      ctx.verify_mode = Puma::MiniSSL::VERIFY_NONE

      engine = Puma::MiniSSL::Engine.server Puma::MiniSSL::SSLContext.new(ctx)
      engine.inject("A" * 100 + "B" * 16_610)

      assert_raises(Puma::MiniSSL::SSLError) { engine.read }
    end
  end

  def test_engine_read_16kb_and_extract_64kb_in_single_call
    skip_if :jruby
    require "openssl"
    ctx = Puma::MiniSSL::Context.new
    ctx.key, ctx.cert = File.expand_path("ssl/puma_keypair.pem", __dir__), File.expand_path("ssl/cert_puma.pem", __dir__)
    raw_c, raw_s = TCPServer.open("127.0.0.1", 0) { |l| [TCPSocket.new("127.0.0.1", l.addr[1]), l.accept] }
    engine = Puma::MiniSSL::Engine.server Puma::MiniSSL::SSLContext.new(ctx)
    server = Puma::MiniSSL::Socket.new raw_s, engine
    client = OpenSSL::SSL::SSLSocket.new(raw_c, OpenSSL::SSL::SSLContext.new).tap { |c| c.sync_close = true }
    Timeout.timeout(10) do
      t = Thread.new { client.connect; client.write "hi" }
      raw_s.wait_readable(1) until server.read_nonblock(2, exception: false) == "hi"
      t.join
      payload = Random.new(1).bytes(16_384)
      t = Thread.new { client.write payload }
      engine.inject raw_s.readpartial(32_768) until (got = engine.read)
      t.join
      assert_equal payload, got.b
      assert_nil engine.read
      4.times { assert_equal 16_384, engine.write(payload) }
      extracted = engine.extract
      assert_equal Encoding::BINARY, extracted.encoding
      assert_operator extracted.bytesize, :>, 65_536
      assert_nil engine.extract
      reader = Thread.new { client.read 65_536 }
      raw_s.write extracted
      assert_equal payload * 4, reader.value.b
    end
  ensure
    [client, server].each { |io| io&.close rescue nil }
  end
end if ::Puma::HAS_SSL
