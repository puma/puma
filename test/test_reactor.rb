# frozen_string_literal: true

require_relative "helper"
require "nio"
require "puma/reactor"
require "socket"

class TestReactor < PumaTest
  parallelize_me!

  WAIT = 10

  class FakeClient
    attr_accessor :timeout_at, :write_pending, :io_ok, :on_wake
    attr_reader :to_io, :peer, :timeout_calls

    def initialize(to_io, peer, timeout_at)
      @to_io = to_io
      @peer = peer
      @timeout_at = timeout_at
      @write_pending = false
      @io_ok = true
      @timeout_calls = 0
    end

    def io_ok?
      @io_ok
    end

    def write_pending?
      @write_pending
    end

    def timeout
      @timeout_calls += 1
      [@timeout_at - TestReactor.now, 0].max
    end
  end

  def self.now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def setup
    @mutex = Mutex.new
    @cond = ConditionVariable.new
    @wakes = []
    @ios = []
    @listener = TCPServer.new("127.0.0.1", 0)
    @reactor = Puma::Reactor.new(:auto) do |client|
      result = client.on_wake ? client.on_wake.call(client) : true
      @mutex.synchronize do
        @wakes << [client, now]
        @cond.broadcast
      end
      result
    end
    @reactor.run
  end

  def teardown
    @reactor.shutdown
    @ios.each { |io| io.close unless io.closed? }
    @listener.close
  end

  def now
    self.class.now
  end

  def client(deadline_in, &on_wake)
    peer = TCPSocket.new("127.0.0.1", @listener.addr[1])
    io = @listener.accept
    @ios << io << peer
    c = FakeClient.new(io, peer, now + deadline_in)
    c.on_wake = on_wake
    c
  end

  def add(*clients)
    clients.each { |c| assert @reactor.add(c) }
  end

  def wakes_of(c)
    @mutex.synchronize { @wakes.select { |w, _| w.equal?(c) }.map(&:last) }
  end

  def wait_for_wakes(c, count = 1)
    deadline = now + WAIT
    @mutex.synchronize do
      until @wakes.count { |w, _| w.equal?(c) } >= count
        remaining = deadline - now
        flunk "timed out after #{WAIT}s waiting for #{count} wake(s)" if remaining <= 0
        @cond.wait(@mutex, remaining)
      end
    end
    wakes_of(c)
  end

  def shutdown
    at = now
    @reactor.shutdown
    at
  end

  def test_readable_client_is_woken_before_its_deadline
    c = client(60)
    add c
    c.peer.write "x"

    woken_at = wait_for_wakes(c).first
    assert_operator woken_at, :<, c.timeout_at
  end

  def test_client_with_pending_write_is_woken_when_writable
    c = client(60)
    c.write_pending = true
    add c

    woken_at = wait_for_wakes(c).first
    assert_operator woken_at, :<, c.timeout_at
  end

  def test_idle_client_is_not_woken_before_shutdown
    c = client(60)
    add c
    wait_until("registration", timeout: WAIT) { @reactor.reactor_size == 1 }

    shutdown_at = shutdown
    assert_equal 1, wakes_of(c).size
    assert_operator wakes_of(c).first, :>=, shutdown_at
  end

  def test_client_times_out_without_any_other_activity
    c = client(0.2)
    add c

    woken_at = wait_for_wakes(c).first
    assert_operator woken_at, :>=, c.timeout_at
  end

  def test_waiting_for_a_deadline_does_not_spin
    c = client(0.3)
    add c

    wait_for_wakes(c)
    assert_operator c.timeout_calls, :<, 100
  end

  def test_mixed_out_of_order_deadlines_each_wake_once_and_never_early
    rng = Random.new(4288)
    short = Array.new(30) { client(0.05 + rng.rand * 0.3) }
    long = Array.new(10) { client(60 + rng.rand) }
    add(*(short + long).shuffle(random: rng))

    short.each do |c|
      woken = wait_for_wakes(c)
      assert_operator woken.first, :>=, c.timeout_at
    end

    shutdown_at = shutdown
    (short + long).each { |c| assert_equal 1, wakes_of(c).size }
    long.each { |c| assert_operator wakes_of(c).first, :>=, shutdown_at }
  end

  def test_deadlines_added_while_waiting_on_a_longer_one
    long = client(60)
    add long
    wait_until("registration", timeout: WAIT) { @reactor.reactor_size == 1 }

    short = client(0.1)
    add short

    woken_at = wait_for_wakes(short).first
    assert_operator woken_at, :>=, short.timeout_at
    assert_empty wakes_of(long)
  end

  def test_client_that_returns_false_stays_in_the_reactor
    c = client(60) { |cl| cl.to_io.read_nonblock(1, exception: false); false }
    add c
    c.peer.write "x"
    wait_for_wakes(c)

    shutdown_at = shutdown
    woken = wakes_of(c)
    assert_equal 2, woken.size
    assert_operator woken.last, :>=, shutdown_at
  end

  def test_deadline_moved_earlier_on_wake_is_honored
    ahead = client(30)
    new_deadline = nil
    c = client(60) do |cl|
      next true if new_deadline
      cl.to_io.read_nonblock(1, exception: false)
      new_deadline = cl.timeout_at = now + 0.1
      false
    end
    add ahead, c
    wait_until("registration", timeout: WAIT) { @reactor.reactor_size == 2 }
    c.peer.write "x"

    woken = wait_for_wakes(c, 2)
    assert_operator woken.last, :>=, new_deadline
    assert_empty wakes_of(ahead)
  end

  def test_deadline_moved_later_on_wake_does_not_hold_up_others
    c = client(0.1) do |cl|
      next true if cl.timeout_at > now + 10
      cl.to_io.read_nonblock(1, exception: false)
      cl.timeout_at = now + 60
      false
    end
    behind = client(0.2)
    add c, behind
    c.peer.write "x"
    wait_for_wakes(c)

    woken_at = wait_for_wakes(behind).first
    assert_operator woken_at, :>=, behind.timeout_at
    assert_equal 1, wakes_of(c).size
  end

  def test_shutdown_wakes_every_waiting_client_exactly_once
    rng = Random.new(1)
    clients = Array.new(20) { client(30 + rng.rand * 30) }
    add(*clients)
    wait_until("registration", timeout: WAIT) { @reactor.reactor_size == clients.size }

    shutdown
    clients.each { |c| assert_equal 1, wakes_of(c).size }
  end

  def test_client_with_bad_io_is_never_woken
    bad = client(0.05)
    bad.io_ok = false
    good = client(0.05)
    add bad, good
    wait_for_wakes(good)

    shutdown
    assert_empty wakes_of(bad)
  end

  def test_client_rejected_by_selector_does_not_stop_the_reactor
    skip_if :jruby, suffix: " - its selector accepts the same IO twice"
    first = client(60)
    rejected = FakeClient.new(first.to_io, first.peer, now + 0.05)
    add first, rejected
    good = client(0.05)
    add good
    wait_for_wakes(good)

    shutdown
    assert_empty wakes_of(rejected)
    assert_equal 1, wakes_of(first).size
  end

  def test_add_after_shutdown_returns_false
    shutdown
    refute @reactor.add(client(1))
  end

  def test_reactor_size_and_max_track_waiting_clients
    a = client(60)
    b = client(60)
    add a, b
    wait_until("2 registered", timeout: WAIT) { @reactor.reactor_size == 2 }

    a.peer.write "x"
    wait_until("1 left", timeout: WAIT) { @reactor.reactor_size == 1 }
    assert_equal 2, @reactor.reactor_max
  end

  def test_invalid_backend_error_and_unsupported_backend_constant
    assert_operator Puma::UnsupportedBackend, :<, StandardError

    error = assert_raises(ArgumentError) do
      Puma::Reactor.new(:nonexistent_selector_backend) { true }
    end

    assert_includes error.message, "unsupported IO selector backend: nonexistent_selector_backend"
    assert_includes error.message, "available backends:"
  end

  BACKENDS = begin
    list = NIO::Selector.backends.map(&:to_sym)
    list.empty? ? [:auto] : list
  end

  # libev's experimental io_uring backend can miss select timeouts when
  # interrupted by SIGCHLD from concurrent subprocess-spawning tests, so run
  # it in the serial class below instead of in parallel.
  PARALLEL_BACKENDS = BACKENDS - [:io_uring]

  PARALLEL_BACKENDS.each do |backend|
    define_method(:"test_seeded_randomized_model_based_interleavings_#{backend}") do
      assert_model_based_interleavings(backend)
    end
  end

  def self.run_model_based_interleavings(test, backend)
    rng = Random.new(4310)
    wakes_mutex = Mutex.new
    wakes_cond = ConditionVariable.new
    wake_events = []
    registered = []
    sockets = []
    listener = TCPServer.new("127.0.0.1", 0)

    reactor = Puma::Reactor.new(backend) do |client|
      woken_at = now
      action = client.on_wake.call(client, woken_at)
      wakes_mutex.synchronize do
        wake_events << [client, woken_at, action]
        wakes_cond.broadcast
      end
      action != :keep
    end

    reactor.run

    begin
      model = {}
      shutting_down = false

      24.times do |idx|
        peer = TCPSocket.new("127.0.0.1", listener.addr[1])
        io = listener.accept
        sockets << io << peer

        deadline_offset =
          case idx % 4
          when 0 then 0.04 + rng.rand * 0.12
          when 1 then 0.15 + rng.rand * 0.15
          when 2 then 30.0 + rng.rand
          else 60.0 + rng.rand
          end

        rearm_once = (idx % 5 == 0)
        move_earlier = (idx % 10 == 0)
        pending_write = (idx % 6 == 0)

        client = FakeClient.new(io, peer, now + deadline_offset)
        client.write_pending = pending_write

        state = {
          ready_at: pending_write ? now : nil,
          timeout_at: client.timeout_at,
          rearmed: false,
          expected_wakes: 1
        }
        model[client] = state

        client.on_wake = lambda do |cl, woken_at|
          if rearm_once && !state[:rearmed] && !shutting_down
            state[:rearmed] = true
            cl.write_pending = false
            cl.to_io.read_nonblock(16, exception: false)
            new_deadline = move_earlier ? (woken_at + 0.05) : (woken_at + 45.0)
            cl.timeout_at = new_deadline
            state[:timeout_at] = new_deadline
            state[:ready_at] = nil
            state[:expected_wakes] += 1
            next :keep
          end

          :done
        end

        registered << client
        test.assert reactor.add(client), "Reactor refused client #{idx} on backend #{backend}"

        if idx % 3 == 0 && !pending_write
          state[:ready_at] = now
          peer.write("x")
        end
      end

      # Wait for all short-deadline and triggered clients to wake before shutting down.
      test.wait_until("short/ready clients to wake on #{backend}", timeout: WAIT) do
        wakes_mutex.synchronize do
          active_clients = registered.select do |c|
            model[c][:timeout_at] < now + 5.0 || model[c][:ready_at]
          end
          active_clients.all? do |c|
            wake_events.count { |w, _, _| w.equal?(c) } >= model[c][:expected_wakes]
          end
        end
      end

      # Before shutdown, reactor_size must match the exact count of still-waiting long-deadline clients.
      expected_waiting = registered.count do |c|
        wakes_mutex.synchronize { wake_events.count { |w, _, _| w.equal?(c) } } < model[c][:expected_wakes]
      end
      test.wait_until("reactor_size to match waiting model on #{backend}", timeout: WAIT) do
        reactor.reactor_size == expected_waiting
      end
      test.assert_operator reactor.reactor_max, :>=, expected_waiting

      shutting_down = true
      shutdown_at = now
      reactor.shutdown

      registered.each do |c|
        events = wake_events.select { |w, _, _| w.equal?(c) }
        state = model[c]

        test.assert_equal state[:expected_wakes], events.size,
          "Unexpected wake count for client on backend #{backend}: #{events.size}"

        last_wake_time = events.last[1]
        if state[:ready_at].nil?
          earliest_allowed = [state[:timeout_at], shutdown_at].min - 0.02
          test.assert_operator last_wake_time, :>=, earliest_allowed,
            "Idle client woke early on backend #{backend}: woke=#{last_wake_time} allowed=#{earliest_allowed}"
        end
      end
    ensure
      reactor.shutdown
      sockets.each { |s| s.close unless s.closed? }
      listener.close unless listener.closed?
    end
  end

  private

  def assert_model_based_interleavings(backend)
    self.class.run_model_based_interleavings(self, backend)
  end
end

# Kept serial for two reasons:
# 1. Puma::Reactor logs escaped wake-block exceptions directly to STDERR,
#    requiring capture_subprocess_io (which reopens process-global FDs).
# 2. libev's experimental io_uring backend can drop select timeouts if
#    interrupted by SIGCHLD from concurrent subprocess-spawning tests.
class TestReactorSerial < PumaTest
  if TestReactor::BACKENDS.include?(:io_uring)
    def test_seeded_randomized_model_based_interleavings_io_uring
      TestReactor.run_model_based_interleavings(self, :io_uring)
    end
  end

  def test_error_in_wake_block_is_logged_and_reactor_keeps_working_across_backends
    TestReactor::BACKENDS.each do |backend|
      mutex = Mutex.new
      cond = ConditionVariable.new
      wakes = []
      sockets = []
      listener = TCPServer.new("127.0.0.1", 0)
      raised = false

      reactor = Puma::Reactor.new(backend) do |client|
        result = client.on_wake ? client.on_wake.call(client) : true
        mutex.synchronize do
          wakes << client
          cond.broadcast
        end
        result
      end

      _, err = capture_subprocess_io do
        reactor.run
        begin
          bad_peer = TCPSocket.new("127.0.0.1", listener.addr[1])
          bad_io = listener.accept
          good_peer = TCPSocket.new("127.0.0.1", listener.addr[1])
          good_io = listener.accept
          sockets.push(bad_io, bad_peer, good_io, good_peer)

          bad = TestReactor::FakeClient.new(bad_io, bad_peer, TestReactor.now + 60)
          bad.on_wake = lambda do |cl|
            next true if raised
            raised = true
            cl.to_io.read_nonblock(16, exception: false)
            raise "boom-#{backend}"
          end
          good = TestReactor::FakeClient.new(good_io, good_peer, TestReactor.now + 0.03)

          assert reactor.add(bad)
          bad_peer.write("x")
          wait_until("bad callback raised on #{backend}", timeout: TestReactor::WAIT) { raised }

          assert reactor.add(good)
          deadline = TestReactor.now + TestReactor::WAIT
          mutex.synchronize do
            until wakes.include?(good)
              remaining = deadline - TestReactor.now
              flunk "timed out waiting for good client on #{backend}" if remaining <= 0
              cond.wait(mutex, remaining)
            end
          end

          assert_equal 0, wakes.count(bad), "Raising client must not be re-woken while running (#{backend})"
          assert_equal 1, wakes.count(good)

          reactor.shutdown
          assert_operator wakes.count(bad), :<=, 1, "Raising client woke more than once on shutdown (#{backend})"
        ensure
          reactor.shutdown
          sockets.each { |s| s.close unless s.closed? }
          listener.close unless listener.closed?
        end
      end

      assert_includes err, "boom-#{backend}"
    end
  end
end
