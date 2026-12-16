require_relative "helper"

if ::Puma::HAS_SSL
  require "puma/minissl"
  require "openssl"
  require "socket"
  require "timeout"
end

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

    def test_engine_read_returns_16kb_record_in_single_call
      with_connected_engine do |client, raw_server, engine|
        payload = Random.new(123).bytes(16_384)
        writer = Thread.new { client.write(payload) }

        ciphertext = +""
        Timeout.timeout(5) do
          while ciphertext.bytesize < payload.bytesize + 22
            raw_server.wait_readable(1)
            ciphertext << raw_server.read_nonblock(32_768)
          end
        end
        writer.join

        engine.inject(ciphertext)
        first = engine.read
        assert_equal payload.bytesize, first.bytesize
        assert_equal payload, first.b
        assert_nil engine.read
      end
    end

    def test_engine_extract_drains_64kb_pending_in_single_call
      with_connected_engine do |client, raw_server, engine|
        chunk = Random.new(456).bytes(16_384)
        expected = chunk * 4

        4.times do
          assert_equal chunk.bytesize, engine.write(chunk)
        end

        extracted = engine.extract
        refute_nil extracted
        assert_equal Encoding::BINARY, extracted.encoding
        assert_operator extracted.bytesize, :>, expected.bytesize
        assert_nil engine.extract

        reader = Thread.new do
          received = +""
          received << client.readpartial(65_536) while received.bytesize < expected.bytesize
          received
        end

        Timeout.timeout(5) { raw_server.write(extracted) }
        assert_equal expected, reader.value.b
      end
    end

    private

    def with_connected_engine
      ctx = Puma::MiniSSL::Context.new
      ctx.key  = File.expand_path "ssl/puma_keypair.pem", __dir__
      ctx.cert = File.expand_path "ssl/cert_puma.pem", __dir__
      ctx.verify_mode = Puma::MiniSSL::VERIFY_NONE

      listener = TCPServer.new "127.0.0.1", 0
      raw_client = TCPSocket.new "127.0.0.1", listener.addr[1]
      raw_server = listener.accept
      listener.close

      engine = Puma::MiniSSL::Engine.server Puma::MiniSSL::SSLContext.new(ctx)
      server = Puma::MiniSSL::Socket.new raw_server, engine

      client_ctx = OpenSSL::SSL::SSLContext.new
      client_ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
      client = OpenSSL::SSL::SSLSocket.new raw_client, client_ctx
      client.sync_close = true

      handshake = Thread.new { client.connect; client.write "hi" }
      Timeout.timeout(5) do
        loop do
          data = server.read_nonblock(16, exception: false)
          break if data == "hi"

          raw_server.wait_readable(1) if data == :wait_readable
        end
      end
      handshake.join

      yield client, raw_server, engine
    ensure
      client&.close rescue nil
      server&.close rescue nil
    end
  end
end if ::Puma::HAS_SSL
