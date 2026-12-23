# frozen_string_literal: true
# Copyright (c) 2011 Evan Phoenix
# Copyright (c) 2005 Zed A. Shaw

require_relative "helper"

require "puma/server"

class TestHandler
  attr_reader :ran_test

  def call(_env)
    @ran_test = true

    [200, { "Content-Type" => "text/plain" }, ["hello!"]]
  end
end

# Direct-embedding smoke tests for `Puma::Server.new`.
# Wire-level error/malformed/size-limit/method contract tests live in
# `test/test_request_invalid_multiple.rb` and `test/test_black_box_http_contract.rb`.
class WebServerTest < PumaTest
  parallelize_me!

  VALID_REQUEST = "GET / HTTP/1.1\r\nHost: www.zedshaw.com\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n"

  def setup
    @tester = TestHandler.new
    @server = Puma::Server.new @tester, nil, { log_writer: Puma::LogWriter.strings, date_header: false }
    @port = (@server.add_tcp_listener "127.0.0.1", 0).addr[1]
    @tcp = "http://127.0.0.1:#{@port}"
    @server.run
  end

  def teardown
    @server.stop(true)
  end

  def test_simple_server
    hit(["#{@tcp}/test"])
    assert @tester.ran_test, "Handler didn't really run"
  end

  def test_requests_count
    assert_equal 0, @server.requests_count
    3.times do
      hit(["#{@tcp}/test"])
    end
    assert_equal 3, @server.requests_count
  end

  def test_trickle_attack
    socket = TCPSocket.new("127.0.0.1", @port)
    request = StringIO.new(VALID_REQUEST)
    while (data = request.read(3))
      socket.write(data)
      socket.flush
    end
    assert_match "hello", socket.read
  ensure
    socket&.close
  end
end
