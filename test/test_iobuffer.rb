# frozen_string_literal: true

require_relative "helper"

require "puma/client"
require "puma/io_buffer"

class TestIOBuffer < PumaTest
  attr_accessor :iobuf
  def setup
    self.iobuf = Puma::IOBuffer.new
  end

  def test_initial_size
    assert_equal 0, iobuf.size
  end

  def test_append_op
    iobuf << "abc"
    assert_equal "abc", iobuf.to_s
    iobuf << "123"
    assert_equal "abc123", iobuf.to_s
    assert_equal 6, iobuf.size
  end

  def test_append
    expected = "mary had a little lamb"
    iobuf.append("mary", " ", "had ", "a little", " lamb")
    assert_equal expected, iobuf.to_s
    assert_equal expected.length, iobuf.size
  end

  def test_reset
    iobuf << "content"
    assert_equal "content", iobuf.to_s
    iobuf.reset
    assert_equal 0, iobuf.size
    assert_equal "", iobuf.to_s
  end

  def test_read_and_reset_with
    skip "native IOBuffer helper only" unless iobuf.respond_to?(:read_and_reset_with)

    iobuf << "HTTP/1.1 200 OK\r\n\r\n"
    body = +"hello world"
    out = iobuf.read_and_reset_with(body)
    assert_equal "HTTP/1.1 200 OK\r\n\r\nhello world", out
    assert_equal Encoding::BINARY, out.encoding
    assert_equal "hello world", body
    assert iobuf.empty?

    assert_equal "only body", iobuf.read_and_reset_with("only body")
    iobuf << "only head"
    assert_equal "only head", iobuf.read_and_reset_with("")
    assert iobuf.empty?
  end

  def test_array_body_bytesize
    skip "native IOBuffer helper only" unless iobuf.respond_to?(:array_body_bytesize)

    assert_equal 0, iobuf.array_body_bytesize([])
    assert_equal 11, iobuf.array_body_bytesize(["hello", "", " world"])
    assert_nil iobuf.array_body_bytesize(["hello", nil, "world"])
    assert_nil iobuf.array_body_bytesize(["hello", 123])

    custom_str = Class.new(String) { def bytesize; 999; end }.new("hi")
    assert_nil iobuf.array_body_bytesize([custom_str])
  end

  def test_write_array
    skip "native IOBuffer helper only" unless iobuf.respond_to?(:write_array)

    iobuf << "H:"
    assert_equal true, iobuf.write_array(["a", "", "bc", "def"], 0, 1024)
    assert_equal "H:abcdef", iobuf.read_and_reset

    parts = ["aaaa", "bbbb", "cccc", "dddd"]
    chunks = []
    idx = 0
    while idx < parts.length
      res = iobuf.write_array(parts, idx, 6)
      break if res == true
      assert_kind_of Integer, res
      idx = res
      chunks << iobuf.read_and_reset
    end
    chunks << iobuf.read_and_reset unless iobuf.empty?
    assert_equal ["aaaabbbb", "ccccdddd"], chunks

    custom_str = Class.new(String).new("x")
    res = iobuf.write_array(["ok", custom_str, "tail"], 0, 1024)
    assert_equal 1, res
    assert_equal "ok", iobuf.read_and_reset
    assert_nil iobuf.write_array(["ok", custom_str, "tail"], 1, 1024)
  end

  def test_write_chunked_and_read_chunked_and_reset
    skip "native IOBuffer helper only" unless iobuf.respond_to?(:write_chunked)

    assert_equal false, iobuf.write_chunked(nil)
    assert_equal false, iobuf.write_chunked("")
    assert iobuf.empty?

    assert_equal true, iobuf.write_chunked("hello")
    assert_equal true, iobuf.write_chunked("a" * 1024)
    assert_equal "5\r\nhello\r\n400\r\n#{'a' * 1024}\r\n", iobuf.read_and_reset

    iobuf << "HTTP/1.1 200 OK\r\n\r\n"
    assert_nil iobuf.read_chunked_and_reset(nil)
    assert_nil iobuf.read_chunked_and_reset("")
    assert_equal "HTTP/1.1 200 OK\r\n\r\n", iobuf.to_s

    first = iobuf.read_chunked_and_reset("hello")
    assert_equal "HTTP/1.1 200 OK\r\n\r\n5\r\nhello\r\n", first
    assert iobuf.empty?

    second = iobuf.read_chunked_and_reset("world!")
    assert_equal "6\r\nworld!\r\n", second
    assert iobuf.empty?
  end

  def test_native_cursor_completes_after_a_short_header_write
    with_native_socket_pair do |writer, reader, capacity|
      headers = Random.new(42).bytes(capacity * 4)
      assert_native_partial_flush(writer, reader, headers, "body bytes") do |sent|
        assert_operator sent, :<, headers.bytesize
      end
    end
  end

  def test_native_cursor_completes_after_a_short_body_write
    with_native_socket_pair do |writer, reader, capacity|
      headers = "HTTP/1.1 200 OK\r\n\r\n"
      body = Random.new(42).bytes(capacity * 4)
      assert_native_partial_flush(writer, reader, headers, body) do |sent|
        assert_operator sent, :>, headers.bytesize
      end
    end
  end

  def test_native_cursor_preserves_the_body_when_the_app_string_changes_during_a_wait
    with_native_socket_pair do |writer, reader, capacity|
      headers = "HTTP/1.1 200 OK\r\n\r\n"
      body = Random.new(42).bytes(capacity * 4)
      replacement = "x" * body.bytesize
      replace_body = -> { body.replace(replacement) }

      assert_native_partial_flush(writer, reader, headers, body, while_blocked: replace_body) do |sent|
        assert_operator sent, :>, headers.bytesize
      end

      assert_equal replacement, body
      refute_predicate body, :frozen?
    end
  end

  def test_native_cursor_times_out_on_a_full_socket_before_writing
    with_native_socket_pair do |writer, reader, capacity|
      filled = 0
      filler = "x" * capacity
      while (sent = writer.write_nonblock(filler, exception: false)) != :wait_writable
        filled += sent
      end
      filled += 1 while writer.write_nonblock("x", exception: false) == 1

      headers = "HTTP/1.1 200 OK\r\n\r\n"
      body = "body bytes"
      iobuf << headers
      error = assert_raises(Puma::ConnectionError) { iobuf.flush_to_socket(writer, body, 0) }
      assert_equal "Socket timeout writing data", error.message
      assert_equal headers, iobuf.to_s

      assert_equal "x" * filled, reader.read(filled)
      assert_equal true, iobuf.flush_to_socket(writer, body, 0)
      writer.close_write
      assert_equal headers + body, reader.read
      assert iobuf.empty?
    end
  end

  def test_native_cursor_raises_if_peer_closes_after_a_short_write
    with_native_socket_pair do |writer, reader, capacity|
      headers = "HTTP/1.1 200 OK\r\n\r\n"
      iobuf << headers
      body = Random.new(42).bytes(capacity * 4)
      job = Thread.new do
        iobuf.flush_to_socket(writer, body, 5)
      rescue StandardError => error
        error
      end

      wait_for_native_partial_flush(job, reader)
      assert_equal headers[0], reader.read(1)
      reader.close

      assert_instance_of Puma::ConnectionError, job.value
    ensure
      job&.kill
      job&.join
    end
  end

  private

  def with_native_socket_pair
    skip "native UNIX socket writes unavailable" unless Puma::HAS_UNIX_SOCKET && iobuf.respond_to?(:flush_to_socket)

    UNIXSocket.pair do |writer, reader|
      probe = Puma::IOBuffer.new
      probe << "p"
      skip "native UNIX socket writes unavailable" unless probe.flush_to_socket(writer) == true
      assert_equal "p", reader.read(1)

      writer.setsockopt(Socket::SOL_SOCKET, Socket::SO_SNDBUF, 1024)
      reader.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 1024)
      send_capacity = writer.getsockopt(Socket::SOL_SOCKET, Socket::SO_SNDBUF).int
      receive_capacity = reader.getsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF).int
      capacity = [send_capacity, receive_capacity, 16 * 1024].max
      yield writer, reader, capacity
    end
  end

  def assert_native_partial_flush(writer, reader, headers, body, while_blocked: nil)
    expected = headers + body
    iobuf << headers
    job = Thread.new do
      iobuf.flush_to_socket(writer, body, 5)
    rescue StandardError => error
      error
    ensure
      writer.close_write
    end

    wait_for_native_partial_flush(job, reader)
    while_blocked&.call

    first = reader.read_nonblock(expected.bytesize, exception: false)
    assert_kind_of String, first
    refute_empty first
    assert_operator first.bytesize, :<, expected.bytesize
    yield first.bytesize
    received = first + reader.read

    assert_equal true, job.value
    assert_equal expected, received
    assert iobuf.empty?
  ensure
    job&.kill
    job&.join
  end

  def wait_for_native_partial_flush(job, reader)
    assert reader.wait_readable(5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    # Leave the peer unread until the writer has filled the send buffer.
    Thread.pass until job.stop? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    assert_equal "sleep", job.status
  end
end
