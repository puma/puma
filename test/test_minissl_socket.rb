# frozen_string_literal: true

require_relative "helper"

if ::Puma::HAS_SSL
  require "puma/minissl"
  require "openssl"
  require "socket"
  require "timeout"
end

class TestMiniSSLSocket < PumaTest
  parallelize_me!

  EXAMPLES = File.expand_path "ssl", __dir__

  def setup
    ctx = Puma::MiniSSL::Context.new
    if Puma.jruby?
      ctx.keystore = "#{EXAMPLES}/keystore.jks"
      ctx.keystore_pass = "jruby_puma"
    else
      ctx.key  = "#{EXAMPLES}/puma_keypair.pem"
      ctx.cert = "#{EXAMPLES}/cert_puma.pem"
    end
    ctx.verify_mode = Puma::MiniSSL::VERIFY_NONE

    listener = TCPServer.new "127.0.0.1", 0
    raw_client = TCPSocket.new "127.0.0.1", listener.addr[1]
    @raw_server = listener.accept
    listener.close
    eng_ctx = Puma::MiniSSL::SSLContext.new(ctx)
    @server = Puma::MiniSSL::Socket.new @raw_server, Puma::MiniSSL::Engine.server(eng_ctx)

    client_ctx = OpenSSL::SSL::SSLContext.new
    client_ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
    @client = OpenSSL::SSL::SSLSocket.new raw_client, client_ctx
    @client.sync_close = true

    handshake = Thread.new { @client.connect; @client.write "ping" }
    assert_equal "ping", server_read(4)
    handshake.join
  end

  def teardown
    @client&.close rescue nil
    @server&.close rescue nil
  end

  def server_read(size)
    Timeout.timeout(5) do
      loop do
        data = @server.read_nonblock size, exception: false
        break data unless data == :wait_readable

        @raw_server.wait_readable 1
      end
    end
  end

  def fill_until_eagain(chunk)
    Timeout.timeout(5) do
      loop { @server.write_nonblock chunk }
    rescue IO::EAGAINWaitWritable
    end
  rescue Timeout::Error
    flunk "write_nonblock blocked on a peer that isn't reading"
  end

  # The kernel can still move queued bytes to the peer after the first EAGAIN,
  # so a single write after filling may succeed. Keep writing until the socket
  # is full again; write_nonblock must report that instead of blocking.
  def test_write_nonblock_raises_eagain_when_peer_does_not_read
    fill_until_eagain "x" * 64 * 1024

    assert_raises(IO::EAGAINWaitWritable) do
      Timeout.timeout(5) { loop { @server.write_nonblock "y" } }
    end
  end

  def test_write_nonblock_exception_false_returns_wait_writable
    fill_until_eagain "x" * 64 * 1024

    result = Timeout.timeout(5) do
      loop do
        r = @server.write_nonblock("y" * 64 * 1024, exception: false)
        break r unless r.is_a?(Integer)
      end
    end
    assert_equal :wait_writable, result
  end

  def test_write_nonblock_retry_delivers_data_once
    assert_retries_deliver_data_once Random.new(42).bytes(16 * 1024 * 1024)
  end

  def test_write_nonblock_retry_delivers_multibyte_data_once
    assert_retries_deliver_data_once "\u20ac" * 2 * 1024 * 1024
  end

  def assert_retries_deliver_data_once(data)
    send_buffer_size = @raw_server.getsockopt(Socket::SOL_SOCKET, Socket::SO_SNDBUF).int
    @raw_server.setsockopt Socket::SOL_SOCKET, Socket::SO_SNDBUF, 16 * 1024
    start_reading = Queue.new
    received = +""
    reader = Thread.new do
      start_reading.pop
      received << @client.readpartial(64 * 1024) while received.bytesize < data.bytesize
    end

    eagain = 0
    n = 0
    Timeout.timeout(10) do
      while n < data.bytesize
        begin
          n += @server.write_nonblock(data.byteslice(n..-1))
        rescue IO::EAGAINWaitWritable
          eagain += 1
          if eagain == 1
            @raw_server.setsockopt Socket::SOL_SOCKET, Socket::SO_SNDBUF, send_buffer_size
            start_reading << true
          end
          assert @server.wait_writable(5), "wait_writable timed out"
          retry
        end
      end
    end
    assert_operator eagain, :>, 0
    assert reader.join(10), "reader timed out"
    assert_equal data.bytesize, received.bytesize
    assert_equal data.b, received.b
  ensure
    reader&.kill
    reader&.join
  end

  def test_write_after_eagain_sends_pending_ciphertext_first
    fill_until_eagain "x" * 64 * 1024
    reader = Thread.new do
      buf = +""
      buf << @client.readpartial(64 * 1024) until buf.end_with?("tail")
      buf
    end

    @server.write "tail"

    assert_match(/x+tail\z/, reader.value)

    assert_equal 4, @server.write_nonblock("next")
    assert_equal "next", @client.readpartial(4)
  end

  def test_write_between_write_nonblock_retries_keeps_data_in_order
    sent = +""
    frame = nil
    index = 0
    loop do
      frame = format("%08d", index) * 2_000
      begin
        @server.write_nonblock frame
      rescue IO::EAGAINWaitWritable
        break
      end
      sent << frame
      index += 1
    end
    sent << frame << "marker" << "end"

    reader = Thread.new { @client.read sent.bytesize }
    Timeout.timeout(5) do
      @server.write "marker"
      begin
        @server.write_nonblock frame
      rescue IO::EAGAINWaitWritable
        @server.wait_writable 1
        retry
      end
      @server.write "end"
    end

    received = reader.value
    assert_equal sent.bytesize, received.bytesize
    assert received == sent, "TLS data arrived out of order or duplicated"
  end

  def test_empty_write_nonblock_keeps_pending_write
    chunk = "x" * 64 * 1024
    sent = 0
    n = nil
    sent += n until (n = @server.write_nonblock(chunk, exception: false)) == :wait_writable

    assert_equal 0, @server.write_nonblock("")

    reader = Thread.new do
      buf = +""
      buf << @client.readpartial(64 * 1024) until buf.end_with?("end")
      buf
    end
    Timeout.timeout(5) do
      @server.wait_writable 1 while (n = @server.write_nonblock(chunk, exception: false)) == :wait_writable
      sent += n
      @server.write "end"
    end

    assert_equal sent + 3, reader.value.bytesize
  end

  def test_wait_writable
    assert @server.wait_writable(1)

    fill_until_eagain "x" * 64 * 1024
    sleep 0.05
    fill_until_eagain "x" * 64 * 1024

    refute @server.wait_writable(0.1)
  end

  def test_close_does_not_block_when_peer_does_not_read
    fill_until_eagain "x" * 64 * 1024

    Timeout.timeout(2) { @server.close }

    assert_predicate @raw_server, :closed?
  rescue Timeout::Error
    flunk "close blocked on a peer that isn't reading"
  end

  def test_close_sends_close_notify
    @server.close

    assert_raises(EOFError) { Timeout.timeout(2) { @client.sysread 16 } }
  end

  def test_large_read_nonblock_and_readpartial
    payload = Random.new(77).bytes(40 * 1024)
    writer = Thread.new { @client.write payload }

    received = +""
    Timeout.timeout(5) do
      received << server_read(16 * 1024) while received.bytesize < payload.bytesize
    end
    writer.join
    assert_equal payload, received.b

    payload2 = Random.new(88).bytes(24 * 1024)
    writer2 = Thread.new { @client.write payload2 }

    received2 = +""
    Timeout.timeout(5) do
      received2 << @server.readpartial(16 * 1024) while received2.bytesize < payload2.bytesize
    end
    writer2.join
    assert_equal payload2, received2.b
  end

  def test_write_buffer_binary_encoding_and_clear_on_full_flush
    buf = @server.instance_variable_get(:@write_buffer)
    assert_equal Encoding::BINARY, buf.encoding
    assert_empty buf

    payload = Random.new(99).bytes(64 * 1024)
    reader = Thread.new do
      got = +""
      got << @client.readpartial(64 * 1024) while got.bytesize < payload.bytesize
      got
    end

    Timeout.timeout(5) do
      off = 0
      while off < payload.bytesize
        slice = off == 0 ? payload : payload.byteslice(off, payload.bytesize - off)
        n = @server.write_nonblock(slice, exception: false)
        if n == :wait_writable
          @server.wait_writable(1)
        else
          off += n
        end
      end
    end

    assert_equal payload, reader.value.b
    after_buf = @server.instance_variable_get(:@write_buffer)
    assert_equal Encoding::BINARY, after_buf.encoding
    assert_empty after_buf
  end

  class DelayedWriteIO
    def initialize(io, waits_per_write: 3, max_chunk: 4096)
      @io = io
      @waits_per_write = waits_per_write
      @max_chunk = max_chunk
      @waits = 0
    end

    def write_nonblock(buf, exception: true)
      if @waits < @waits_per_write
        @waits += 1
        return :wait_writable unless exception

        raise IO::EAGAINWaitWritable
      end
      @waits = 0
      chunk = @max_chunk && buf.bytesize > @max_chunk ? buf.byteslice(0, @max_chunk) : buf
      @io.write_nonblock(chunk, exception: exception)
    end

    def wait_writable(timeout = nil)
      @io.wait_writable(timeout)
    end

    def read_nonblock(*args, **kwargs)
      @io.read_nonblock(*args, **kwargs)
    end

    def readpartial(*args)
      @io.readpartial(*args)
    end

    def flush
      @io.flush
    end

    def close
      @io.close
    end

    def closed?
      @io.closed?
    end
  end

  def with_delayed_server_socket(waits_per_write: 3, max_chunk: 4096)
    engine = @server.instance_variable_get(:@engine)
    delayed_io = DelayedWriteIO.new(@raw_server, waits_per_write: waits_per_write, max_chunk: max_chunk)
    Puma::MiniSSL::Socket.new(delayed_io, engine)
  end

  def write_all_with_retries(sock, data)
    retries = 0
    off = 0
    Timeout.timeout(5) do
      while off < data.bytesize
        slice = off == 0 ? data : data.byteslice(off, data.bytesize - off)
        loop do
          n = sock.write_nonblock(slice, exception: false)
          if n == :wait_writable
            retries += 1
          else
            off += n
            break
          end
        end
      end
    end
    retries
  end

  def test_write_nonblock_retry_with_frozen_and_mutable_binary
    sock = with_delayed_server_socket(waits_per_write: 4, max_chunk: 4096)

    [
      Random.new(11).bytes(8 * 1024).freeze,
      Random.new(12).bytes(48 * 1024).freeze,
      Random.new(13).bytes(8 * 1024),
      Random.new(14).bytes(48 * 1024)
    ].each do |payload|
      reader = Thread.new do
        got = +""
        got << @client.readpartial(64 * 1024) while got.bytesize < payload.bytesize
        got
      end

      retries = write_all_with_retries(sock, payload)
      assert_operator retries, :>, 0
      assert_equal payload.b, reader.value.b
    end
  end

  def test_write_nonblock_retry_with_multibyte_utf8_and_split_char_boundary
    sock = with_delayed_server_socket(waits_per_write: 4, max_chunk: 4096)

    # 3-byte UTF-8 char (€): 16384 % 3 == 1 splits mid-character across TLS records.
    # 2-byte UTF-8 char (é): exercises valid UTF-8 chunk boundary.
    [
      ("\u20ac" * 2_000).freeze,
      ("\u20ac" * 10_000).freeze,
      +"\u20ac" * 10_000,
      +"\u00e9" * 20_000
    ].each do |payload|
      reader = Thread.new do
        got = +""
        got << @client.readpartial(64 * 1024) while got.bytesize < payload.bytesize
        got
      end

      retries = write_all_with_retries(sock, payload)
      assert_operator retries, :>, 0
      assert_equal payload.b, reader.value.b
    end
  end

  def test_write_nonblock_retry_after_mutating_mutable_buffer_sends_new_data
    sock = with_delayed_server_socket(waits_per_write: 2, max_chunk: 65_536)

    buf = +"AAAA" * 100
    original = buf.dup
    assert_equal :wait_writable, sock.write_nonblock(buf, exception: false)

    # Mutate buf in-place before retrying: must NOT treat mutated buf as matching owed bytes.
    buf.replace("BBBB" * 100)
    expected = original + buf

    reader = Thread.new do
      got = +""
      got << @client.readpartial(4096) while got.bytesize < expected.bytesize
      got
    end

    Timeout.timeout(5) do
      loop do
        n = sock.write_nonblock(buf, exception: false)
        break if n.is_a?(Integer)
      end
    end

    assert_equal expected, reader.value
  end

  def test_write_nonblock_retry_with_different_data_prefix_and_mixed_encodings
    sock = with_delayed_server_socket(waits_per_write: 2, max_chunk: 65_536)

    # 1. Retry with shorter data -> treated as new write (both original and short delivered).
    first = "hello world!".b.freeze
    shorter = "hi".b.freeze
    assert_equal :wait_writable, sock.write_nonblock(first, exception: false)

    expected1 = first + shorter
    reader1 = Thread.new { @client.read(expected1.bytesize) }
    Timeout.timeout(5) do
      loop do
        n = sock.write_nonblock(shorter, exception: false)
        break if n.is_a?(Integer)
      end
    end
    assert_equal expected1, reader1.value.b

    # 2. Retry with longer data starting with owed prefix (and mixed UTF-8 / BINARY encoding).
    prefix = "caf\u00e9-" * 10
    extended = (prefix + "tail").b
    assert_equal :wait_writable, sock.write_nonblock(prefix, exception: false)

    reader2 = Thread.new { @client.read(prefix.bytesize) }
    wrote = nil
    Timeout.timeout(5) do
      loop do
        n = sock.write_nonblock(extended, exception: false)
        if n.is_a?(Integer)
          wrote = n
          break
        end
      end
    end
    assert_equal prefix.bytesize, wrote
    assert_equal prefix.b, reader2.value.b

    # 3. Retry with same-length different data -> treated as new write.
    a = "aaaa"
    b = "bbbb"
    assert_equal :wait_writable, sock.write_nonblock(a, exception: false)
    reader3 = Thread.new { @client.read(8) }
    Timeout.timeout(5) do
      loop do
        n = sock.write_nonblock(b, exception: false)
        break if n.is_a?(Integer)
      end
    end
    assert_equal "aaaabbbb", reader3.value
  end

  def test_write_after_write_nonblock_with_same_and_extended_data
    sock = with_delayed_server_socket(waits_per_write: 1, max_chunk: 65_536)

    # Exact same data passed to write after write_nonblock :wait_writable -> delivered once.
    chunk = "same-payload".b.freeze
    assert_equal :wait_writable, sock.write_nonblock(chunk, exception: false)
    reader1 = Thread.new { @client.read(chunk.bytesize) }
    assert_equal chunk.bytesize, sock.write(chunk)
    assert_equal chunk, reader1.value.b

    # Extended data starting with owed prefix passed to write -> prefix delivered once + tail.
    prefix = "prefix-data"
    extended = prefix + "-plus-tail"
    assert_equal :wait_writable, sock.write_nonblock(prefix, exception: false)
    reader2 = Thread.new { @client.read(extended.bytesize) }
    assert_equal extended.bytesize, sock.write(extended)
    assert_equal extended, reader2.value
  end

  def test_peercert_negative_cache_only_after_handshake
    ctx = Puma::MiniSSL::Context.new
    if Puma.jruby?
      ctx.keystore = "#{EXAMPLES}/keystore.jks"
      ctx.keystore_pass = "jruby_puma"
    else
      ctx.key  = "#{EXAMPLES}/puma_keypair.pem"
      ctx.cert = "#{EXAMPLES}/cert_puma.pem"
    end
    ctx.verify_mode = Puma::MiniSSL::VERIFY_NONE

    listener = TCPServer.new "127.0.0.1", 0
    raw_client = TCPSocket.new "127.0.0.1", listener.addr[1]
    raw_server = listener.accept
    listener.close

    engine = Puma::MiniSSL::Engine.server(Puma::MiniSSL::SSLContext.new(ctx))
    calls = 0
    engine.singleton_class.prepend(Module.new do
      define_method(:peercert) do
        calls += 1
        super()
      end
    end)

    sock = Puma::MiniSSL::Socket.new(raw_server, engine)

    # During handshake (init? == true), nil must NOT be cached.
    assert_predicate engine, :init?
    assert_nil sock.peercert
    assert_nil sock.peercert
    assert_equal 2, calls

    client_ctx = OpenSSL::SSL::SSLContext.new
    client_ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
    client = OpenSSL::SSL::SSLSocket.new(raw_client, client_ctx)
    client.sync_close = true

    handshake = Thread.new { client.connect; client.write "ok" }
    Timeout.timeout(5) do
      loop do
        d = sock.read_nonblock(16, exception: false)
        break if d == "ok"

        raw_server.wait_readable(1) if d == :wait_readable
      end
    end
    handshake.join

    # After handshake completes (init? == false), nil MUST be cached.
    refute_predicate engine, :init?
    5.times { assert_nil sock.peercert }
    assert_equal 3, calls
  ensure
    client&.close rescue nil
    sock&.close rescue nil
  end

  def test_peercert_not_negatively_cached_before_client_cert_handshake
    cert_dir = File.expand_path "ssl/client_certs", __dir__
    ctx = Puma::MiniSSL::Context.new
    if Puma.jruby?
      ctx.keystore = "#{cert_dir}/server.p12"
      ctx.keystore_type = "pkcs12"
      ctx.keystore_pass = "jruby_puma"
      ctx.truststore = "#{cert_dir}/ca_store.p12"
      ctx.truststore_type = "pkcs12"
      ctx.truststore_pass = "jruby_puma"
    else
      ctx.key  = "#{cert_dir}/server.key"
      ctx.cert = "#{cert_dir}/server.crt"
      ctx.ca   = "#{cert_dir}/ca.crt"
    end
    ctx.verify_mode = Puma::MiniSSL::VERIFY_PEER

    listener = TCPServer.new "127.0.0.1", 0
    raw_client = TCPSocket.new "127.0.0.1", listener.addr[1]
    raw_server = listener.accept
    listener.close

    engine = Puma::MiniSSL::Engine.server(Puma::MiniSSL::SSLContext.new(ctx))
    calls = 0
    engine.singleton_class.prepend(Module.new do
      define_method(:peercert) do
        calls += 1
        super()
      end
    end)

    sock = Puma::MiniSSL::Socket.new(raw_server, engine)

    # Calling peercert before handshake returns nil without caching false.
    assert_nil sock.peercert
    assert_equal 1, calls

    client_ctx = OpenSSL::SSL::SSLContext.new
    client_ctx.cert = OpenSSL::X509::Certificate.new(File.read("#{cert_dir}/client.crt"))
    client_ctx.key = OpenSSL::PKey::RSA.new(File.read("#{cert_dir}/client.key"))
    client_ctx.ca_file = "#{cert_dir}/ca.crt"
    client_ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
    client = OpenSSL::SSL::SSLSocket.new(raw_client, client_ctx)
    client.sync_close = true

    handshake = Thread.new { client.connect; client.write "ok" }
    Timeout.timeout(5) do
      loop do
        d = sock.read_nonblock(16, exception: false)
        break if d == "ok"

        raw_server.wait_readable(1) if d == :wait_readable
      end
    end
    handshake.join

    cert = sock.peercert
    assert_instance_of OpenSSL::X509::Certificate, cert
    assert_equal "/DC=net/DC=puma/CN=localhost", cert.subject.to_s
    assert_same cert, sock.peercert
    assert_equal 2, calls
  ensure
    client&.close rescue nil
    sock&.close rescue nil
  end
end if ::Puma::HAS_SSL
