# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/tmp_path"

class TestPumaUnixSocket < PumaTest
  include TmpPath

  App = lambda { |env| [200, {}, ["Works"]] }

  def teardown
    return if skipped?
    @server&.stop(true)
  end

  def server_unix(type)
    @tmp_socket_path = type == :unix ? tmp_path('.sock') : "@TestPumaUnixSocket"
    @server = Puma::Server.new App, nil, {date_header: false}
    @server.add_unix_listener @tmp_socket_path
    @server.run
  end

  def test_server_unix
    skip_unless :unix
    server_unix :unix
    sock = UNIXSocket.new @tmp_socket_path

    sock << "GET / HTTP/1.0\r\nHost: blah.com\r\n\r\n"

    expected = "HTTP/1.0 200 OK\r\ncontent-length: 5\r\n\r\nWorks"

    assert_equal expected, sock.read(expected.size)
  end

  def test_server_aunix
    skip_unless :aunix
    server_unix :aunix
    sock = UNIXSocket.new @tmp_socket_path.sub(/\A@/, "\0")

    sock << "GET / HTTP/1.0\r\nHost: blah.com\r\n\r\n"

    expected = "HTTP/1.0 200 OK\r\ncontent-length: 5\r\n\r\nWorks"

    assert_equal expected, sock.read(expected.size)
  end

  def remote_addr_unix(options, request)
    @tmp_socket_path = tmp_path('.sock')
    app = lambda { |env| [200, {}, [env['REMOTE_ADDR']]] }
    @server = Puma::Server.new app, nil, { date_header: false }.merge(options)
    @server.add_unix_listener @tmp_socket_path
    @server.run
    sock = UNIXSocket.new @tmp_socket_path
    sock << request
    sock.read.split("\r\n\r\n", 2).last
  ensure
    sock&.close
    @server&.stop(true)
    @server = nil
  end

  def test_unix_remote_address_default_socket
    skip_unless :unix
    addr = remote_addr_unix({}, "GET / HTTP/1.0\r\nX-Forwarded-For: 203.0.113.9\r\n\r\n")
    assert_equal '127.0.0.1', addr
  end

  def test_unix_remote_address_header
    skip_unless :unix
    opts = { remote_address: :header, remote_address_header: 'HTTP_X_FORWARDED_FOR' }

    addr = remote_addr_unix(opts, "GET / HTTP/1.0\r\nX-Forwarded-For: 203.0.113.9\r\n\r\n")
    assert_equal '203.0.113.9', addr

    addr = remote_addr_unix(opts, "GET / HTTP/1.0\r\n\r\n")
    assert_equal '127.0.0.1', addr
  end

  def test_unix_remote_address_proxy_protocol
    skip_unless :unix
    opts = { remote_address: :proxy_protocol, remote_address_proxy_protocol: :v1 }

    addr = remote_addr_unix(opts, "PROXY TCP4 198.51.100.7 192.0.2.1 1000 80\r\nGET / HTTP/1.0\r\n\r\n")
    assert_equal '198.51.100.7', addr

    addr = remote_addr_unix(opts, "GET / HTTP/1.0\r\n\r\n")
    assert_equal '127.0.0.1', addr
  end

  def test_unix_remote_address_value
    skip_unless :unix
    opts = { remote_address: :value, remote_address_value: '10.9.9.9' }

    addr = remote_addr_unix(opts, "GET / HTTP/1.0\r\n\r\n")
    assert_equal '10.9.9.9', addr
  end

  def test_unix_inherited_listener_remote_address
    skip_unless :unix
    skip_if :jruby, suffix: ' - for_fd on UNIXServer raises ClassCastException'
    @tmp_socket_path = tmp_path('.sock')
    unix_server = UNIXServer.new(@tmp_socket_path)
    app = lambda { |env| [200, {}, [env['REMOTE_ADDR']]] }
    @server = Puma::Server.new app, nil, {
      date_header: false,
      remote_address: :header,
      remote_address_header: 'HTTP_X_FORWARDED_FOR'
    }
    @server.binder.inherit_unix_listener(@tmp_socket_path, unix_server.fileno)
    unix_server.autoclose = false
    @server.run

    sock = UNIXSocket.new @tmp_socket_path
    sock << "GET / HTTP/1.0\r\nX-Forwarded-For: 203.0.113.9\r\n\r\n"
    assert_equal '203.0.113.9', sock.read.split("\r\n\r\n", 2).last
    sock.close

    sock = UNIXSocket.new @tmp_socket_path
    sock << "GET / HTTP/1.0\r\n\r\n"
    assert_equal '127.0.0.1', sock.read.split("\r\n\r\n", 2).last
  ensure
    sock&.close
    @server&.stop(true)
    @server = nil
  end

  def test_unix_inherited_tcp_server_wrapper_remote_address
    skip_unless :unix
    skip_if :jruby, suffix: ' - for_fd on UNIXServer raises ClassCastException'
    @tmp_socket_path = tmp_path('.sock')
    unix_server = UNIXServer.new(@tmp_socket_path)
    tcp_wrapped = TCPServer.for_fd(unix_server.fileno)
    unix_server.autoclose = false

    app = lambda { |env| [200, {}, [env['REMOTE_ADDR']]] }
    @server = Puma::Server.new app, nil, {
      date_header: false,
      remote_address: :header,
      remote_address_header: 'HTTP_X_FORWARDED_FOR'
    }
    @server.binder.inherit_unix_listener(@tmp_socket_path, tcp_wrapped)
    @server.run

    sock = UNIXSocket.new @tmp_socket_path
    sock << "GET / HTTP/1.0\r\nX-Forwarded-For: 203.0.113.9\r\n\r\n"
    assert_equal '203.0.113.9', sock.read.split("\r\n\r\n", 2).last
    sock.close

    sock = UNIXSocket.new @tmp_socket_path
    sock << "GET / HTTP/1.0\r\n\r\n"
    assert_equal '127.0.0.1', sock.read.split("\r\n\r\n", 2).last
  ensure
    sock&.close
    @server&.stop(true)
    @server = nil
  end
end
