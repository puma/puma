# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/test_puma/puma_socket"

class TestOutOfBandServer < PumaTest
  parallelize_me!

  include TestPuma
  include TestPuma::PumaSocket

  HOST = HOST4

  def setup
    @host = HOST
    @server = nil
    @oob_finished = ConditionVariable.new
    @app_finished = ConditionVariable.new
  end

  def teardown
    @app_released = true
    @oob_finished.broadcast
    @app_finished.broadcast
    @server&.stop true
  end

  def oob_server(**options)
    @request_count = 0
    @oob_count = 0
    in_oob = Mutex.new
    @mutex = Mutex.new
    oob_wait = options.delete(:oob_wait)
    oob = {
      block: -> do
        in_oob.synchronize do
          @mutex.synchronize do
            @oob_count += 1
            @oob_finished.signal
            @oob_finished.wait(@mutex, 1) if oob_wait
          end
        end
      end
    }
    app_wait = options.delete(:app_wait)
    app = ->(_) do
      raise 'OOB conflict' if in_oob.locked?
      @mutex.synchronize do
        @request_count += 1
        @app_finished.signal
        if app_wait
          count = @request_count
          @app_finished.wait(@mutex, 1) until @request_count > count || @app_released
        end
      end
      [200, {}, [""]]
    end

    options[:min_threads] ||= 1
    options[:max_threads] ||= 1
    options[:log_writer]  ||= Puma::LogWriter.strings

    @server = Puma::Server.new app, nil, out_of_band: [oob], **options
    @bind_port = (@server.add_tcp_listener @host, 0).addr[1]
    @server.run
    @reactor = @server.instance_variable_get(:@reactor)
  end

  # Sequential requests should trigger out_of_band after every request.
  def test_sequential
    n = 100
    oob_server
    n.times do
      @mutex.synchronize do
        send_http GET_10
        @oob_finished.wait(@mutex, 1)
      end
    end
    assert_equal n, @request_count
    assert_equal n, @oob_count
  end

  # Stream of requests on concurrent connections should trigger
  # out_of_band hooks only once after the final request.
  def test_stream
    oob_server app_wait: true, max_threads: 2
    n = 100
    Array.new(n) { send_http GET_10 }
    wait_until("all requests to enter the app", timeout: 5) { @mutex.synchronize { @request_count == n } }
    @mutex.synchronize do
      @app_released = true
      @app_finished.broadcast
      @oob_finished.wait(@mutex, 1)
    end
    assert_equal n, @request_count
    assert_equal 1, @oob_count
  end

  # New requests should not get processed while OOB is running.
  def test_request_overlapping_hook
    oob_server oob_wait: true, max_threads: 2

    # Establish connection for Req2 before OOB
    req2 = new_socket
    wait_until("second connection to enter the reactor", timeout: 5) { @reactor.reactor_size == 1 }

    @mutex.synchronize do
      send_http GET_10
      @oob_finished.wait(@mutex) # enter OOB

      handoff = Queue.new
      @server.define_singleton_method(:hand_to_thread_pool) do |client|
        handoff << true
        super(client)
      end
      req2 << GET_10
      Timeout.timeout(5) { handoff.pop }

      @oob_finished.signal # exit OOB
      # Req2 should be processed now.
      @oob_finished.wait(@mutex, 1) # enter OOB
      @oob_finished.signal # exit OOB
    end

    refute_match(/OOB conflict/, req2.read)
  end

  # Partial requests should not trigger OOB.
  def test_partial_request
    oob_server
    socket = new_socket
    wait_until("connection to enter the reactor", timeout: 5) { @reactor.reactor_size == 1 }
    socket.close
    wait_until("connection to leave the reactor", timeout: 5) { @reactor.reactor_size.zero? }
    assert_equal 0, @oob_count
  end

  # OOB should be triggered following a completed request
  # concurrent with other partial requests.
  def test_partial_concurrent
    oob_server max_threads: 2
    @mutex.synchronize do
      send_http GET_10
      100.times { new_socket.close }
      @oob_finished.wait(@mutex, 1)
    end
    assert_equal 1, @oob_count
  end

  # OOB should block new connections from being accepted.
  def test_blocks_new_connection
    oob_server oob_wait: true, max_threads: 2
    @mutex.synchronize do
      send_http GET_10
      @oob_finished.wait(@mutex)

      waiting = Queue.new
      pool = @server.instance_variable_get(:@thread_pool)
      pool.define_singleton_method(:wait_while_out_of_band_running) do
        waiting << true
        super()
      end
      socket = new_socket
      Timeout.timeout(5) { waiting.pop }
      wait_until("accept loop to block") { @server.thread.stop? }
      assert @server.binder.ios.last.wait_readable(0), "New connection accepted during out of band"
      socket.close
      @oob_finished.signal
    end
  end
end
