# frozen_string_literal: true

require_relative '../plugin'

# Built-in plugin implementing `idle_timeout` over `launcher.stats` + `launcher.stop`.
# Enabled automatically when `idle_timeout` is configured in the DSL or CLI.
Puma::Plugin.create do
  def start(launcher)
    timeout = launcher.options[:idle_timeout]
    return unless timeout && timeout > 0

    @launcher = launcher
    @timeout = timeout.to_f
    @poll_interval = [@timeout / 4.0, 1.0].min
    @poll_interval = 0.05 if @poll_interval < 0.05
    @stopped = false

    launcher.events.after_stopped { @stopped = true }

    in_background do
      watch
    end
  end

  private

  def watch
    last_active_at = monotonic_now
    last_snapshot = nil

    until @stopped
      sleep @poll_interval
      break if @stopped

      stats = @launcher.stats
      now = monotonic_now

      if active?(stats, last_snapshot)
        last_active_at = now
        last_snapshot = snapshot(stats)
      else
        last_snapshot ||= snapshot(stats)
        if now - last_active_at >= @timeout
          if stats[:worker_status]
            @launcher.log_writer.log "- All workers reached idle timeout"
          else
            @launcher.log_writer.log "- Idle timeout reached"
          end
          @launcher.stop
          break
        end
      end
    end
  end

  def active?(stats, last_snapshot)
    if (workers = stats[:worker_status])
      expected_workers = [@launcher.options[:workers].to_i, stats[:workers].to_i].max
      return true if workers.empty?
      return true if stats[:booted_workers].to_i < expected_workers
      return true if stats[:old_workers].to_i > 0
      return true if workers.any? { |w| !w[:booted] || w[:last_status].nil? || w[:last_status].empty? }
      return true if workers.any? { |w| w[:last_status][:busy_threads].to_i > 0 }

      current = snapshot(stats)
      !last_snapshot.nil? && current != last_snapshot
    else
      return true unless stats.key?(:requests_count)
      return true if stats[:busy_threads].to_i > 0

      current = snapshot(stats)
      !last_snapshot.nil? && current != last_snapshot
    end
  end

  def snapshot(stats)
    if (workers = stats[:worker_status])
      workers.each_with_object({}) do |w, h|
        h[w[:pid]] = w[:last_status][:requests_count].to_i
      end
    else
      stats[:requests_count].to_i
    end
  end

  def monotonic_now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
