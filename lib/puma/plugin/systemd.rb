# frozen_string_literal: true

require_relative '../plugin'

# Puma's systemd integration allows Puma to inform systemd:
#  1. when it has successfully started
#  2. when it is starting shutdown
#  3. at startup and then periodically for a liveness check with a watchdog thread
#  4. periodically set the status
Puma::Plugin.create do
  def start(launcher)
    require_relative '../sd_notify'

    launcher.log_writer.log "* Enabling systemd notification integration"

    extend_timeout_usec = Puma::SdNotify.extend_timeout_usec
    if extend_timeout_usec.positive?
      extend_timeout_max_usec = Puma::SdNotify.extend_timeout_max_usec
      extend_sleep_time = extend_timeout_usec / usec_per_sec / 2
      extend_deadline = monotonic_time + extend_timeout_max_usec / usec_per_sec if extend_timeout_max_usec.positive?

      pipe_r, @extend_stop = IO.pipe

      launcher.log_writer.log "Extending systemd startup timeout every #{extend_sleep_time.round(1)} sec"

      @extend_thread = Thread.new do
        Puma.set_thread_name "systemd extend"
        begin
          loop do
            break if IO.select([pipe_r], nil, nil, 0)

            usec = extend_timeout_usec
            if extend_deadline
              remaining_usec = ((extend_deadline - monotonic_time) * usec_per_sec).ceil
              break unless remaining_usec.positive?

              usec = [usec, remaining_usec].min
            end

            begin
              Puma::SdNotify.extend_timeout(usec)
            rescue Puma::SdNotify::NotifyError
              break
            end
            break if usec < extend_timeout_usec

            break if IO.select([pipe_r], nil, nil, extend_sleep_time)
          end
        ensure
          pipe_r.close
        end
      end
    end

    # hook_events
    launcher.events.after_booted do
      stop_extending
      Puma::SdNotify.ready
    end
    launcher.events.after_stopped do
      stop_extending
      Puma::SdNotify.stopping
    end
    launcher.events.before_restart { Puma::SdNotify.reloading }

    # start watchdog
    if Puma::SdNotify.watchdog?
      ping_f = watchdog_sleep_time

      in_background do
        launcher.log_writer.log "Pinging systemd watchdog every #{ping_f.round(1)} sec"
        notify_every(ping_f, launcher.log_writer, "watchdog") { Puma::SdNotify.watchdog }
      end
    end

    # start status loop
    instance = self
    sleep_time = 1.0
    in_background do
      launcher.log_writer.log "Sending status to systemd every #{sleep_time.round(1)} sec"
      notify_every(sleep_time, launcher.log_writer, "status") { Puma::SdNotify.status(instance.status) }
    end
  end

  def status
    if clustered?
      messages = stats[:worker_status].map do |worker|
        common_message(worker[:last_status])
      end.join(',')

      "Puma #{Puma::Const::VERSION}: cluster: #{booted_workers}/#{workers}, worker_status: [#{messages}]"
    else
      "Puma #{Puma::Const::VERSION}: worker: #{common_message(stats)}"
    end
  end

  private

  def usec_per_sec
    1_000_000.0
  end

  # Each notification opens a socket, so it can fail temporarily (e.g. EMFILE).
  # Watchdog pings run at half of systemd's deadline, so retry sooner than the
  # next interval. Log once per outage.
  def notify_every(interval, log_writer, name)
    failing = false
    loop do
      sleep(failing ? interval / 5 : interval)
      begin
        yield
        failing = false
      rescue Puma::SdNotify::NotifyError => e
        log_writer.log "systemd #{name} notification failed: #{e.message}. Retrying" unless failing
        failing = true
      end
    end
  end

  def stop_extending
    stop = @extend_stop
    thread = @extend_thread
    @extend_stop = nil
    @extend_thread = nil

    begin
      stop&.close
    rescue IOError
    end
    thread&.join
  end

  def monotonic_time
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def watchdog_sleep_time
    usec = Integer(ENV["WATCHDOG_USEC"])

    sec_f = usec / usec_per_sec
    # "It is recommended that a daemon sends a keep-alive notification message
    # to the service manager every half of the time returned here."
    sec_f / 2
  end

  def stats
    Puma.stats_hash
  end

  def clustered?
    stats.has_key?(:workers)
  end

  def workers
    stats.fetch(:workers, 1)
  end

  def booted_workers
    stats.fetch(:booted_workers, 1)
  end

  def common_message(stats)
    "{ #{stats[:running]}/#{stats[:max_threads]} threads, #{stats[:pool_capacity]} available, #{stats[:backlog]} backlog }"
  end
end
