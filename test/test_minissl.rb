require_relative "helper"

require "puma/minissl" if ::Puma::HAS_SSL

class TestMiniSSL < PumaTest

  if Puma.jruby?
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

    def test_raises_with_invalid_key_password_command
      ctx = Puma::MiniSSL::Context.new
      ctx.key_password_command = '/unreadable/decrypt_command'

      assert_raises(Errno::ENOENT) { ctx.key_password }
    end

    def test_raises_with_invalid_ssl_ciphersuites
      skip('Requires TLSv1.3') unless Puma::MiniSSL::HAS_TLS1_3

      ctx = Puma::MiniSSL::Context.new
      ctx.key  = File.expand_path "ssl/puma_keypair.pem", __dir__
      ctx.cert = File.expand_path "ssl/cert_puma.pem", __dir__
      ctx.ssl_ciphersuites = 'TLS_BOGUS'

      exception = assert_raises(Puma::MiniSSL::SSLError) do
        Puma::MiniSSL::SSLContext.new(ctx)
      end

      assert_includes exception.message, "SSL_CTX_set_ciphersuites: error with parameter 'ssl_ciphersuites':"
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
end if ::Puma::HAS_SSL
