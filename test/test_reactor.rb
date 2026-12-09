# frozen_string_literal: true

require_relative "helper"
require "puma/reactor"
require "socket"
require "weakref"

class TestReactor < PumaTest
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

  def wait_until(message = "condition")
    deadline = now + WAIT
    @mutex.synchronize do
      until yield
        remaining = deadline - now
        flunk "timed out after #{WAIT}s waiting for #{message}" if remaining <= 0
        @cond.wait(@mutex, remaining)
      end
    end
  end

  def wait_for_wakes(c, count = 1)
    wait_until("#{count} wake(s)") { @wakes.count { |w, _| w.equal?(c) } >= count }
    wakes_of(c)
  end

  def poll_until(message)
    deadline = now + WAIT
    until yield
      flunk "timed out after #{WAIT}s waiting for #{message}" if now > deadline
      sleep 0.005
    end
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
    poll_until("registration") { @reactor.reactor_size == 1 }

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
    poll_until("registration") { @reactor.reactor_size == 1 }

    short = client(0.1)
    add short

    woken_at = wait_for_wakes(short).first
    assert_operator woken_at, :>=, short.timeout_at
    assert_empty wakes_of(long)
  end

  def test_clients_with_equal_deadlines_wake_in_registration_order
    anchor = client(60)
    first = client(60)
    second = client(60)
    later = client(60)
    first.timeout_at = second.timeout_at = now + 0.1
    later.timeout_at = first.timeout_at + 0.1

    add anchor, first, second, later
    wait_for_wakes(later)

    assert_equal [first, second, later], @mutex.synchronize { @wakes.map(&:first) }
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
    poll_until("registration") { @reactor.reactor_size == 2 }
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
    poll_until("registration") { @reactor.reactor_size == clients.size }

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
    poll_until("2 registered") { @reactor.reactor_size == 2 }

    a.peer.write "x"
    poll_until("1 left") { @reactor.reactor_size == 1 }
    assert_equal 2, @reactor.reactor_max
  end

  def test_error_in_wake_block_is_logged_and_reactor_keeps_working
    raised = false
    bad = client(60) do |cl|
      next true if raised
      raised = true
      raise "boom"
    end
    good = client(0.1)

    _, err = capture_subprocess_io do
      add bad
      bad.peer.write "x"
      wait_for_wakes(bad)
      add good
      wait_for_wakes(good)
    end

    assert_includes err, "boom"
  end

  def test_replacing_selector_on_auto_reactor_uses_replaced_selector
    woken = []
    reactor = Puma::Reactor.new(:auto) do |client|
      woken << client
      true
    end

    monitor_class = Struct.new(:io, :interests, :value)
    stub_selector = Class.new do
      attr_reader :closed, :registered

      def initialize(monitor_class)
        @monitor_class = monitor_class
        @monitors = {}.compare_by_identity
        @registered = []
        @closed = false
        @woken = false
      end

      def register(io, interests)
        @registered << io
        @monitors[io] = @monitor_class.new(io, interests, nil)
      end

      def deregister(io)
        @monitors.delete(io)
      end

      def wakeup
        @woken = true
      end

      def close
        @closed = true
        @monitors.clear
      end

      def select(_timeout)
        if (monitor = @monitors.values.first)
          yield monitor
        elsif @woken
          @woken = false
        else
          throw :stub_done
        end
      end
    end.new(monitor_class)

    original = reactor.instance_variable_get(:@selector)
    refute_nil original
    original.close
    reactor.instance_variable_set(:@selector, stub_selector)

    c = client(60)
    assert reactor.add(c)
    catch(:stub_done) { reactor.run(false) }

    assert_equal [c.to_io], stub_selector.registered
    assert_equal [c], woken
    assert_equal 0, reactor.reactor_size

    reactor.shutdown
    reactor.run(false)
    assert stub_selector.closed
  end

  def test_native_arm_failure_returns_false_and_duplicate_returns_true
    skip "requires Puma::NativeSelector" unless defined?(Puma::NativeSelector)

    native = @reactor.instance_variable_get(:@native_selector)
    c = client(60)

    native.stub(:arm, false) do
      refute @reactor.add(c)
    end
    assert_equal 0, @reactor.reactor_size

    native.stub(:arm, :duplicate) do
      assert @reactor.add(c)
    end
    assert_equal 0, @reactor.reactor_size
  end

  def test_deadline_moved_earlier_and_later_within_early_heap
    anchor = client(60)
    early_later = client(60)
    early_moved = client(60)
    early_later.timeout_at = now + 0.15
    early_moved.timeout_at = now + 0.25

    phase = 0
    early_moved.on_wake = proc do |cl|
      phase += 1
      if phase == 1
        cl.to_io.read_nonblock(1, exception: false)
        cl.timeout_at = now + 0.05
        false
      elsif phase == 2
        cl.timeout_at = now + 60
        false
      else
        true
      end
    end

    add anchor, early_later, early_moved
    poll_until("3 registered") { @reactor.reactor_size == 3 }

    # Wake early_moved via IO to move its deadline earlier than early_later
    early_moved.peer.write "x"
    wait_for_wakes(early_moved, 2)
    assert_empty wakes_of(early_later)

    # Second wake moved early_moved to +60s, so early_later must still time out on schedule
    woken_at = wait_for_wakes(early_later).first
    assert_operator woken_at, :>=, early_later.timeout_at
    assert_equal 2, wakes_of(early_moved).size
  end

  def test_closed_io_timeout_disarm_frees_native_slot
    skip "requires Puma::NativeSelector" unless defined?(Puma::NativeSelector)

    c1 = client(0.05)
    add c1
    poll_until("c1 registered") { @reactor.reactor_size == 1 }

    # Close the socket while armed so fast_get_fd returns -1 during timeout disarm
    c1.to_io.close
    wait_for_wakes(c1)

    c2 = client(60)
    add c2
    c2.peer.write "x"
    wait_for_wakes(c2)
  end
end

class TestReactorTimeoutQueue < PumaTest
  TimeoutEntry = Struct.new(:timeout_at)

  def test_completed_clients_can_be_collected_while_other_clients_wait
    skip "requires synchronous garbage collection" unless Puma::IS_MRI

    reactor = Puma::Reactor.new(:auto) { true }
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
    reactor.send(:insert_timeout, TimeoutEntry.new(deadline))
    reactor.send(:insert_timeout, TimeoutEntry.new(deadline - 2))
    # Let the thread holding temporary strong references exit before collecting.
    main, early = Thread.new do
      [remove_client(reactor, deadline + 1), remove_client(reactor, deadline - 1)]
    end.value

    GC.start

    refute main.weakref_alive?
    refute early.weakref_alive?
  ensure
    if reactor
      reactor.run
      reactor.shutdown
    end
  end

  def test_early_heap_ordering_and_interior_deletions
    reactor = Puma::Reactor.new(:auto) { true }
    rng = Random.new(12345)
    base = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 100

    # Anchor establishes a high @last_timeout_at so subsequent entries enter @early_heap
    anchor = TimeoutEntry.new(base + 1000.0)
    reactor.send(:insert_timeout, anchor)

    # Mix distinct and duplicate deadlines to exercise sift-up, sift-down, and FIFO tie-breaking
    entries = Array.new(80) do |i|
      t = (i % 7).zero? ? base + 10.0 : base + (rng.rand(40) * 0.5)
      TimeoutEntry.new(t)
    end
    entries.each { |e| reactor.send(:insert_timeout, e) }

    # Delete a mix of roots, interior nodes (triggering both sift-up and sift-down), and tail nodes
    deleted = {}
    deleted.compare_by_identity
    [0, 1, 2, 5, 13, 27, 41, 63, 79, 10, 20, 30, 50].each do |idx|
      e = entries[idx]
      assert reactor.send(:delete_timeout, e)
      refute reactor.send(:delete_timeout, e)
      deleted[e] = true
    end

    # Expected order: remaining entries sorted by (timeout_at, insertion index)
    expected = entries.each_with_index.reject { |e, _| deleted[e] }
                      .sort_by { |e, i| [e.timeout_at, i] }
                      .map(&:first)

    # Pop everything from @early_heap via collect_expired_early_locked
    popped = []
    reactor.send(:collect_expired_early_locked, base + 500.0, popped)
    assert_equal expected, popped

    # Delete anchor (head slot) and verify main lane empties cleanly
    assert reactor.send(:delete_timeout, anchor)
    refute reactor.send(:delete_timeout, anchor)
  ensure
    if reactor
      reactor.run
      reactor.shutdown
    end
  end

  private

  def remove_client(reactor, deadline)
    client = TimeoutEntry.new(deadline)
    reactor.send(:insert_timeout, client)
    assert reactor.send(:delete_timeout, client)
    WeakRef.new(client)
  end
end
