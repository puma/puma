# frozen_string_literal: true

require "nio"
require_relative "duel_helper"

# Puma::Reactor tracks open keep-alive and slow-client sockets and wakes
# them when readable or timed out. With hundreds of idle keep-alive
# connections sitting in the reactor (as happens behind nginx/ALB/Envoy),
# every active request cycle registers, wakes, and checks timeouts.
#
# StubSelector drives the nio4r reactor in memory without selector syscalls.
# It parks the reactor's fiber between cycles so each measurement uses a
# running reactor with 0 or 600 idle connections.

# Keep idle clients registered throughout the run while preserving deadline order.
IDLE_DEADLINE_OFFSET = 3600.0

class FakeReactorClient
  attr_accessor :timeout_at

  def initialize(timeout_at)
    @timeout_at = timeout_at
  end

  def to_io
    self
  end

  def io_ok?
    true
  end

  def write_pending?
    false
  end

  def timeout
    [@timeout_at - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max
  end
end

class StubMonitor
  attr_accessor :value, :interests

  def initialize(io, interests)
    @io = io
    @interests = interests
  end
end

class StubSelector
  attr_accessor :ready_client

  def initialize(reactor)
    @reactor = reactor
    @fiber = Fiber.new { reactor.run(false) }
    @monitors = {}.compare_by_identity
    @ready_client = nil
    @wakeup_pending = false
  end

  def advance
    @fiber.resume
  end

  def stop
    return unless @fiber.alive?

    @reactor.shutdown
    advance
  end

  def register(io, interests)
    @monitors[io] = StubMonitor.new(io, interests)
  end

  def deregister(io)
    @monitors.delete(io)
  end

  def wakeup
    @wakeup_pending = true
  end

  def close
    @monitors.clear
  end

  def select(_timeout)
    monitor = nil
    until (@ready_client && (monitor = @monitors[@ready_client.to_io])) || @wakeup_pending
      Fiber.yield
    end

    @wakeup_pending = false
    if monitor
      @ready_client = nil
      yield monitor
    end
  end
end

def stub_reactor
  reactor = Puma::Reactor.new(NIO::Selector.backends.first) { |_client| true }
  selector = StubSelector.new(reactor)
  reactor.instance_variable_get(:@selector).close
  reactor.instance_variable_set(:@selector, selector)
  [reactor, selector]
end

def build_reactor(idle_count)
  reactor, selector = stub_reactor

  base = Process.clock_gettime(Process::CLOCK_MONOTONIC) + IDLE_DEADLINE_OFFSET
  idle_count.times do |i|
    reactor.add(FakeReactorClient.new(base + (i * 0.001)))
  end

  active = FakeReactorClient.new(base + 10.0)

  # Drain initial registrations into the reactor.
  selector.advance

  [reactor, selector, active, base + 20.0]
end

def build_mixed_timeout_reactor(idle_count)
  reactor, selector = stub_reactor

  now = Process.clock_gettime(Process::CLOCK_MONOTONIC) + IDLE_DEADLINE_OFFSET
  idle_count.times do |i|
    added_at = now + (i * 0.001)
    reactor.add(FakeReactorClient.new(added_at + ((i % 10).zero? ? 30.0 : 65.0)))
  end
  reactor.add(FakeReactorClient.new(now + (idle_count * 0.001) + 65.0 - 0.002))

  active = FakeReactorClient.new(now + 31.0)

  selector.advance

  [reactor, selector, active, now + 31.0]
end

def run_reactor_cycle(reactor, selector, active, next_timeout)
  active.timeout_at = next_timeout
  selector.ready_client = active
  reactor.add(active)
  selector.advance
end

duel "reactor: wakeup + re-register with 0 idle clients", teardown: -> { @selector&.stop } do
  once do
    @reactor, @selector, @active, @ts = build_reactor(0)
  end
  @ts += 0.001
  run_reactor_cycle(@reactor, @selector, @active, @ts)
end

duel "reactor: wakeup + re-register with 600 idle clients", teardown: -> { @selector&.stop } do
  once do
    @reactor, @selector, @active, @ts = build_reactor(600)
  end
  @ts += 0.001
  run_reactor_cycle(@reactor, @selector, @active, @ts)
end

duel "reactor: wakeup + re-register among 600 idle clients on mixed timeouts",
     teardown: -> { @selector&.stop } do
  once do
    @reactor, @selector, @active, @ts = build_mixed_timeout_reactor(600)
  end
  @ts += 0.001
  run_reactor_cycle(@reactor, @selector, @active, @ts)
end
