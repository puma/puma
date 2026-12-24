# frozen_string_literal: true

require_relative "helper"
require "puma/configuration"
require "puma/events"
require "puma/log_writer"
require "puma/plugin/idle_timeout"

class TestPluginIdleTimeout < PumaTest
  class FakeLauncher
    attr_reader :options, :events, :log_writer, :stopped

    def initialize(options:, stats_proc:)
      @options = options
      @stats_proc = stats_proc
      @events = Puma::Events.new
      @log_writer = Puma::LogWriter.strings
      @stopped = false
    end

    def stats
      @stats_proc.call
    end

    def stop
      @stopped = true
      @events.fire_after_stopped!
    end
  end

  def run_plugin(launcher)
    bg = nil
    plugin = Puma::Plugins.find("idle_timeout").new
    plugin.define_singleton_method(:in_background) { |&blk| bg = blk }
    plugin.start(launcher)
    return nil unless bg

    Thread.new(&bg)
  end

  def test_dsl_idle_timeout_loads_builtin_plugin_once
    conf = Puma::Configuration.new do |c|
      c.idle_timeout 5
      c.idle_timeout 10
    end
    conf.clamp

    assert_equal 10, conf.options[:idle_timeout]
    assert conf.plugins.loaded?(:idle_timeout)
  end

  def test_single_mode_stops_after_idle_timeout
    stats = { requests_count: 0, busy_threads: 0 }
    launcher = FakeLauncher.new(options: { idle_timeout: 0.2 }, stats_proc: -> { stats.dup })

    t = run_plugin(launcher)
    assert t.join(2), "idle_timeout plugin did not stop launcher"
    assert launcher.stopped
    assert_includes launcher.log_writer.stdout.string, "- Idle timeout reached"
  end

  def test_single_mode_resets_timer_on_keep_alive_requests_and_busy_threads
    stats = { requests_count: 0, busy_threads: 0 }
    launcher = FakeLauncher.new(options: { idle_timeout: 0.3 }, stats_proc: -> { stats.dup })

    t = run_plugin(launcher)
    begin
      # Simulate keep-alive requests incrementing requests_count without new accepts
      3.times do
        sleep 0.15
        stats[:requests_count] += 1
        refute launcher.stopped, "should not stop while requests_count is advancing"
      end

      # Simulate a long-running request with busy_threads > 0
      stats[:busy_threads] = 1
      sleep 0.45
      refute launcher.stopped, "should not stop while busy_threads > 0"

      # Request completes; now server should stop after idle_timeout
      stats[:busy_threads] = 0
      stats[:requests_count] += 1
      assert t.join(2), "idle_timeout plugin did not stop launcher after becoming idle"
      assert launcher.stopped
    ensure
      launcher.events.fire_after_stopped!
      t&.join(1)
    end
  end

  def test_cluster_mode_waits_for_boot_and_stops_when_all_workers_idle
    stats = {
      workers: 2,
      booted_workers: 1,
      old_workers: 0,
      worker_status: [
        { pid: 101, booted: true, last_status: { requests_count: 0, busy_threads: 0 } },
        { pid: 102, booted: false, last_status: {} },
      ],
    }
    launcher = FakeLauncher.new(options: { idle_timeout: 0.25 }, stats_proc: -> { stats })

    t = run_plugin(launcher)
    begin
      sleep 0.35
      refute launcher.stopped, "should not stop while workers are still booting"

      stats[:booted_workers] = 2
      stats[:worker_status][1] = { pid: 102, booted: true, last_status: { requests_count: 0, busy_threads: 0 } }

      assert t.join(2), "idle_timeout plugin did not stop cluster launcher"
      assert launcher.stopped
      assert_includes launcher.log_writer.stdout.string, "- All workers reached idle timeout"
    ensure
      launcher.events.fire_after_stopped!
      t&.join(1)
    end
  end

  def test_cluster_mode_does_not_stop_during_phased_restart
    stats = {
      workers: 1,
      booted_workers: 1,
      old_workers: 1,
      worker_status: [
        { pid: 101, booted: true, last_status: { requests_count: 0, busy_threads: 0 } },
      ],
    }
    launcher = FakeLauncher.new(options: { idle_timeout: 0.2 }, stats_proc: -> { stats })

    t = run_plugin(launcher)
    begin
      sleep 0.35
      refute launcher.stopped, "should not stop while old_workers > 0"
    ensure
      launcher.events.fire_after_stopped!
      t&.join(1)
    end
  end

  def test_cluster_mode_waits_for_fresh_checkins_before_stopping
    boot_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    stats = {
      workers: 2,
      booted_workers: 2,
      old_workers: 0,
      worker_status: [
        { pid: 101, booted: true, last_checkin_monotonic: boot_time, last_status: { requests_count: 0, busy_threads: 0 } },
        { pid: 102, booted: true, last_checkin_monotonic: boot_time, last_status: { requests_count: 0, busy_threads: 0 } },
      ],
    }
    launcher = FakeLauncher.new(options: { idle_timeout: 0.2 }, stats_proc: -> { stats })

    t = run_plugin(launcher)
    begin
      sleep 0.35
      refute launcher.stopped, "should not stop while worker checkins are older than the idle deadline"

      # Fresh checkin reports activity on worker 101 -> timer resets
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      stats[:worker_status][0][:last_checkin_monotonic] = now
      stats[:worker_status][0][:last_status] = { requests_count: 1, busy_threads: 0 }
      stats[:worker_status][1][:last_checkin_monotonic] = now
      sleep 0.1
      refute launcher.stopped, "should reset timer when fresh checkin reports new requests"

      # After timeout elapses, fresh idle checkins from all workers allow shutdown
      sleep 0.25
      fresh = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      stats[:worker_status][0][:last_checkin_monotonic] = fresh
      stats[:worker_status][1][:last_checkin_monotonic] = fresh

      assert t.join(2), "idle_timeout plugin did not stop once all workers had fresh idle checkins"
      assert launcher.stopped
    ensure
      launcher.events.fire_after_stopped!
      t&.join(1)
    end
  end

  def test_single_mode_does_not_reset_backlog_max
    require "net/http"
    require "socket"
    require "puma/launcher"

    sock = TCPServer.new("127.0.0.1", 0)
    port = sock.addr[1]
    sock.close

    conf = Puma::Configuration.new(idle_timeout: 4, binds: ["tcp://127.0.0.1:#{port}"], threads: [1, 1]) do |c|
      c.app { |_| sleep 0.15; [200, {}, ["ok"]] }
    end
    launcher = Puma::Launcher.new(conf, log_writer: Puma::LogWriter.strings)
    t = Thread.new { launcher.run }
    begin
      sleep 0.2
      reqs = Array.new(3) { Thread.new { Net::HTTP.get(URI("http://127.0.0.1:#{port}/")) } }
      reqs.each(&:join)

      # Wait past idle_timeout plugin poll_interval (1.0s) but well under idle_timeout (4s)
      sleep 1.2
      stats = launcher.stats
      assert_equal 3, stats[:requests_count]
      assert_operator stats[:backlog_max], :>=, 1, "idle_timeout plugin should not reset backlog_max"
    ensure
      launcher.stop
      t.join(5)
    end
  end

  def test_standalone_puma_server_stops_after_idle_timeout
    server = Puma::Server.new(->(_) { [200, {}, ["ok"]] }, nil, idle_timeout: 0.25, log_writer: Puma::LogWriter.strings)
    server.add_tcp_listener("127.0.0.1", 0)
    begin
      t = server.run
      assert t.join(2), "standalone Puma::Server with idle_timeout did not stop"
    ensure
      server.stop(true)
    end
  end
end
