# frozen_string_literal: true

require_relative "helper"
require "puma/cluster"
require "puma/configuration"
require "puma/events"
require "puma/log_writer"

class TestClusterWorkerHandle < PumaTest
  def with_clocks(wall:, monotonic:)
    orig_clock_gettime = Process.method(:clock_gettime)
    clock_stub = ->(clock_id, *args) do
      if clock_id == Process::CLOCK_MONOTONIC && args.empty?
        monotonic.call
      else
        orig_clock_gettime.call(clock_id, *args)
      end
    end

    Time.stub(:now, wall) do
      Process.stub(:clock_gettime, clock_stub) do
        yield
      end
    end
  end

  def new_cluster(options = {})
    opts = Puma::Configuration::DEFAULTS.merge(
      workers: 2,
      worker_timeout: 30,
      worker_boot_timeout: 15,
      worker_shutdown_timeout: 30,
      worker_check_interval: 5
    ).merge(options)

    launcher = Struct.new(:log_writer, :events, :config, :options).new(
      Puma::LogWriter.strings,
      Puma::Events.new,
      nil,
      opts
    )

    Puma::Cluster.new(launcher)
  end

  def test_uptime_ignores_wall_clock_step_backward
    wall = Time.utc(2026, 1, 1, 12, 0, 0)
    mono = 1000.0

    with_clocks(wall: -> { wall }, monotonic: -> { mono }) do
      w = Puma::Cluster::WorkerHandle.new(0, 1234, 0, worker_timeout: 30, worker_boot_timeout: 15)
      assert_equal wall, w.started_at

      # Wall clock steps backward by 120s while 2.5 real seconds elapse
      wall -= 120
      mono += 2.5

      assert_in_delta 2.5, w.uptime, 0.001
    end
  end

  def test_ping_timeout_uses_monotonic_clock_while_keeping_wall_clock_last_checkin
    wall = Time.utc(2026, 1, 1, 12, 0, 0)
    mono = 1000.0
    opts = { worker_timeout: 30, worker_boot_timeout: 15 }

    with_clocks(wall: -> { wall }, monotonic: -> { mono }) do
      w = Puma::Cluster::WorkerHandle.new(0, 1234, 0, opts)
      assert_in_delta 1015.0, w.ping_timeout, 0.001
      assert_equal wall, w.last_checkin

      wall += 1
      mono += 1.0
      w.boot!
      assert_in_delta 1031.0, w.ping_timeout, 0.001
      assert_equal wall, w.last_checkin

      wall += 4
      mono += 4.0
      w.ping!("{}")
      assert_in_delta 1035.0, w.ping_timeout, 0.001
      assert_equal wall, w.last_checkin
    end
  end

  def test_term_shutdown_timeout_uses_monotonic_clock
    wall = Time.utc(2026, 1, 1, 12, 0, 0)
    mono = 1000.0
    signals = []

    with_clocks(wall: -> { wall }, monotonic: -> { mono }) do
      Process.stub(:kill, ->(sig, pid) { signals << [sig, pid] }) do
        w = Puma::Cluster::WorkerHandle.new(0, 1234, 0, worker_shutdown_timeout: 30)

        w.term
        assert_equal [["TERM", 1234]], signals

        # Wall clock jumps forward +600s, only 5 real seconds elapsed: must stay TERM
        wall += 600
        mono += 5.0
        w.term
        assert_equal "TERM", w.signal
        assert_equal [["TERM", 1234], ["TERM", 1234]], signals

        # Wall clock jumps backward -1200s, 31 real seconds elapsed since first term: must escalate to KILL
        wall -= 1200
        mono += 26.0
        w.term
        assert_equal "KILL", w.signal
        assert_equal [["TERM", 1234], ["TERM", 1234], ["KILL", 1234]], signals
      end
    end
  end

  def test_timeout_workers_ignores_wall_clock_forward_step
    wall = Time.utc(2026, 1, 1, 12, 0, 0)
    mono = 1000.0
    killed = []

    with_clocks(wall: -> { wall }, monotonic: -> { mono }) do
      Process.stub(:kill, ->(sig, pid) { killed << [sig, pid] }) do
        cluster = new_cluster(worker_timeout: 30)
        w = Puma::Cluster::WorkerHandle.new(0, 1234, 0, cluster.options)
        w.boot!
        cluster.workers << w

        # Wall clock jumps forward 120s (> worker_timeout), only 5 real seconds elapsed
        wall += 120
        mono += 5.0
        cluster.send(:timeout_workers)

        refute w.term?
        assert_empty killed
      end
    end
  end

  def test_timeout_workers_kills_hung_worker_despite_wall_clock_backward_step
    wall = Time.utc(2026, 1, 1, 12, 0, 0)
    mono = 1000.0
    killed = []

    with_clocks(wall: -> { wall }, monotonic: -> { mono }) do
      Process.stub(:kill, ->(sig, pid) { killed << [sig, pid] }) do
        cluster = new_cluster(worker_timeout: 30)
        w = Puma::Cluster::WorkerHandle.new(0, 1234, 0, cluster.options)
        w.boot!
        cluster.workers << w

        # Wall clock jumps backward 120s while 31 real seconds elapse
        wall -= 120
        mono += 31.0
        cluster.send(:timeout_workers)

        assert w.term?
        assert_equal "KILL", w.signal
        assert_equal [["KILL", 1234]], killed
      end
    end
  end

  def test_check_workers_schedule_ignores_wall_clock_steps
    wall = Time.utc(2026, 1, 1, 12, 0, 0)
    mono = 1000.0
    checks = 0

    with_clocks(wall: -> { wall }, monotonic: -> { mono }) do
      cluster = new_cluster(worker_check_interval: 5)

      cluster.stub(:timeout_workers, -> { checks += 1 }) do
        cluster.stub(:wait_workers, nil) do
          cluster.stub(:cull_workers, nil) do
            cluster.stub(:spawn_workers, nil) do
              mono += 0.1
              cluster.check_workers
              assert_equal 1, checks

              # Wall clock jumps forward 120s, only 1 real second elapsed: should not check yet
              wall += 120
              mono += 1.0
              cluster.check_workers
              assert_equal 1, checks

              # Wall clock jumps backward 240s, 5 real seconds elapsed since last check: must check
              wall -= 240
              mono += 4.5
              cluster.check_workers
              assert_equal 2, checks
            end
          end
        end
      end
    end
  end

  def test_workers_to_cull_uses_monotonic_start_time
    wall = Time.utc(2026, 1, 1, 12, 0, 0)
    mono = 1000.0

    with_clocks(wall: -> { wall }, monotonic: -> { mono }) do
      cluster = new_cluster(worker_culling_strategy: :oldest)
      w0 = Puma::Cluster::WorkerHandle.new(0, 1001, 0, cluster.options)

      # Wall clock steps backward before worker 1 is spawned
      wall -= 120
      mono += 5.0
      w1 = Puma::Cluster::WorkerHandle.new(1, 1002, 0, cluster.options)

      cluster.workers.replace([w1, w0])
      assert_equal [w0], cluster.workers_to_cull(1)

      cluster.options[:worker_culling_strategy] = :youngest
      assert_equal [w1], cluster.workers_to_cull(1)
    end
  end
end
