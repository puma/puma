# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"

# Black-box end-to-end tests for Unix domain sockets, abstract Unix sockets,
# and `set_remote_address` behavior over Unix listeners.
class TestPumaUnixSocket < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  def test_server_unix
    skip_unless :unix

    config = <<~RUBY
      date_header false
      app { |_env| [200, {}, ["Works"]] }
    RUBY

    with_puma_server(bind: :unix, config: config) do |server|
      response = server.request("GET / HTTP/1.0\r\nHost: blah.com\r\n\r\n", unix: true)

      assert_equal "HTTP/1.0 200 OK\r\ncontent-length: 5\r\n\r\nWorks", response.raw
      assert_lowercase_wire_headers response
    end
  end

  def test_server_aunix
    skip_unless :aunix

    abstract_name = "@TestPumaUnixSocket-#{Process.pid}-#{SecureRandom.hex(4)}"
    config = <<~RUBY
      date_header false
      app { |_env| [200, {}, ["Works"]] }
    RUBY

    with_puma_server(bind: "unix://#{abstract_name}", config: config) do |server|
      response = server.request("GET / HTTP/1.0\r\nHost: blah.com\r\n\r\n", unix_path: abstract_name)

      assert_equal "HTTP/1.0 200 OK\r\ncontent-length: 5\r\n\r\nWorks", response.raw
      assert_lowercase_wire_headers response
    end
  end

  def test_unix_remote_address_default_socket
    skip_unless :unix

    config = <<~RUBY
      date_header false
      app { |env| [200, {}, [env["REMOTE_ADDR"]]] }
    RUBY

    with_puma_server(bind: :unix, config: config) do |server|
      response = server.request("GET / HTTP/1.0\r\nX-Forwarded-For: 203.0.113.9\r\n\r\n", unix: true)

      assert_equal "127.0.0.1", response.body
    end
  end

  def test_unix_remote_address_header
    skip_unless :unix

    config = <<~RUBY
      date_header false
      set_remote_address header: "X-Forwarded-For"
      app { |env| [200, {}, [env["REMOTE_ADDR"]]] }
    RUBY

    with_puma_server(bind: :unix, config: config) do |server|
      with_header = server.request("GET / HTTP/1.0\r\nX-Forwarded-For: 203.0.113.9\r\n\r\n", unix: true)
      assert_equal "203.0.113.9", with_header.body

      without_header = server.request("GET / HTTP/1.0\r\n\r\n", unix: true)
      assert_equal "127.0.0.1", without_header.body
    end
  end

  def test_unix_remote_address_proxy_protocol
    skip_unless :unix

    config = <<~RUBY
      date_header false
      set_remote_address proxy_protocol: :v1
      app { |env| [200, {}, [env["REMOTE_ADDR"]]] }
    RUBY

    with_puma_server(bind: :unix, config: config) do |server|
      proxied = server.request(
        "PROXY TCP4 198.51.100.7 192.0.2.1 1000 80\r\nGET / HTTP/1.0\r\n\r\n",
        unix: true
      )
      assert_equal "198.51.100.7", proxied.body

      direct = server.request("GET / HTTP/1.0\r\n\r\n", unix: true)
      assert_equal "127.0.0.1", direct.body
    end
  end

  def test_unix_remote_address_value
    skip_unless :unix

    config = <<~RUBY
      date_header false
      set_remote_address "10.9.9.9"
      app { |env| [200, {}, [env["REMOTE_ADDR"]]] }
    RUBY

    with_puma_server(bind: :unix, config: config) do |server|
      response = server.request("GET / HTTP/1.0\r\n\r\n", unix: true)

      assert_equal "10.9.9.9", response.body
    end
  end
end
