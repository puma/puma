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
end
