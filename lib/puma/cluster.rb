# frozen_string_literal: true

require_relative 'runner'
require_relative 'util'
require_relative 'plugin'
require_relative 'cluster/worker_handle'
require_relative 'cluster/worker'

module Puma
  # This class is instantiated by the `Puma::Launcher` and used
  # to boot and serve a Ruby application when puma "workers" are needed
  # i.e. when using multi-processes. For example `$ puma -w 5`
  #
  # An instance of this class will spawn the number of processes passed in
  # via the `spawn_workers` method call. Each worker will have it's own
  # instance of a `Puma::Server`.
  class Cluster < Runner
    MOLD_FORK_FORMAT = "L"
    MOLD_FORK_BYTES = 4

    def initialize(launcher)
      super(launcher)

      @phase = 0
      @workers = []
      @next_check = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      @pending_phased_restart = false
      @promoted_mold = nil
      @mold = nil
      @retired_molds = []
      @mold_ready = false
      @mold_threshold_index = 0
    end

    # Returns the list of cluster worker handles.
    # @return [Array<Puma::Cluster::WorkerHandle>]
    attr_reader :workers

    def stop_workers
      log "- Gracefully shutting down workers..."
      (@workers + molds).each { |x| x.term }

      begin
        loop do
          wait_workers
          break if @workers.reject {|w| w.pid.nil?}.empty? && molds.empty?
          sleep 0.2
        end
      rescue Interrupt
        log "! Cancelled waiting for workers"
      end
    end

    def start_phased_restart(refork = false)
      @events.fire_before_restart!
      @phase += 1
      if refork
        log "- Starting worker refork, phase: #{@phase}"
      else
        log "- Starting phased worker restart, phase: #{@phase}"
      end

      # Be sure to change the directory again before loading
      # the app. This way we can pick up new code.
      dir = @launcher.restart_dir
      log "+ Changing to #{dir}"
      Dir.chdir dir
    end

    def redirect_io
      super

      @workers.each { |x| x.hup }
    end

    def spawn_workers
      diff = @options[:workers] - @workers.size
      return if diff < 1 || @promoted_mold

      if @options[:mold_worker] && !preload? && @mold.nil?
        spawn_initial_mold
        return
      end

      master = Process.pid
      if @options[:fork_worker]
        @fork_writer << "-1\n"
      end

      diff.times do
        idx = next_worker_index

        if @options[:fork_worker] && idx != 0
          @fork_writer << "#{idx}\n"
          pid = nil
        elsif @mold
          @fork_writer << [idx].pack(MOLD_FORK_FORMAT)
          pid = nil
        else
          pid = spawn_worker(idx, master)
        end

        debug "Spawned worker: #{pid}"
        @workers.insert(idx, WorkerHandle.new(idx, pid, @phase, @options))
      end

      if @options[:fork_worker] && all_workers_in_phase?
        @fork_writer << "0\n"

        if worker_at(0).phase > 0
          @fork_writer << "-2\n"
        end
      end
    end

    # @version 5.0.0
    def spawn_worker(idx, master)
      @config.run_hooks(:before_worker_fork, idx, @log_writer)

      pid = fork { worker(idx, master) }

      @config.run_hooks(:after_worker_fork, idx, @log_writer)
      pid
    end

    def cull_workers
      diff = @workers.size - @options[:workers]
      return if diff < 1
      debug "Culling #{diff} workers"

      workers = workers_to_cull(diff)
      debug "Workers to cull: #{workers.inspect}"

      workers.each do |worker|
        log "- Worker #{worker.index} (PID: #{worker.pid}) terminating"
        worker.term
      end
    end

    def workers_to_cull(diff)
      workers = @workers.sort_by(&:started_at_monotonic)

      # In fork_worker mode, worker 0 acts as our master process.
      # We should avoid culling it to preserve copy-on-write memory gains.
      workers.reject! { |w| w.index == 0 } if @options[:fork_worker]

      workers[cull_start_index(diff), diff]
    end

    def cull_start_index(diff)
      case @options[:worker_culling_strategy]
      when :oldest
        0
      else # :youngest
        -diff
      end
    end

    # @!attribute [r] next_worker_index
    def next_worker_index
      occupied_positions = @workers.map(&:index)
      idx = 0
      idx += 1 until !occupied_positions.include?(idx)
      idx
    end

    def worker_at(idx)
      @workers.find { |w| w.index == idx }
    end

    def all_workers_booted?
      @workers.count { |w| !w.booted? } == 0
    end

    def all_workers_in_phase?
      @workers.all? { |w| w.phase == @phase }
    end

    def check_workers(refork = false)
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return if @next_check >= now

      @next_check = now + @options[:worker_check_interval]

      timeout_workers
      wait_workers
      cull_workers
      spawn_workers

      if all_workers_booted?
        # If we're running at proper capacity, check to see if
        # we need to phase any workers out (which will restart
        # in the right phase).
        #
        w = @workers.find { |x| x.phase < @phase }

        if w
          if refork
            log "- Stopping #{w.pid} for refork..."
          else
            log "- Stopping #{w.pid} for phased upgrade..."
          end

          unless w.term?
            w.term
            log "- #{w.signal} sent to #{w.pid}..."
          end
        end
      end

      t = @workers.reject(&:term?)
      t.map!(&:ping_timeout)

      @next_check = [t.min, @next_check].compact.min
      if @options[:fork_worker] && @workers.any?(&:term?)
        # Orphaned workers cannot wake the master through worker 0 as they exit.
        @next_check = [@next_check, Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.1].min
      end
    end

    def worker(index, master, mold: false)
      @workers = []

      @master_read.close
      @suicide_pipe.close
      @fork_writer.close

      pipes = { check_pipe: @check_pipe, worker_write: @worker_write }
      if refork?
        pipes[:fork_pipe] = @fork_pipe
        pipes[:wakeup] = @wakeup
      end

      new_worker = Worker.new index: index,
                              master: master,
                              launcher: @launcher,
                              pipes: pipes,
                              app: (app if preload?),
                              mold: mold
      new_worker.run
    end

    def restart
      stop
    end

    def phased_restart(refork = false)
      return false if @options[:preload_app] && !refork

      @pending_phased_restart = refork ? :refork : true
      wakeup!

      true
    end

    def stop
      @status = :stop
      wakeup!
    end

    def stop_blocked
      @status = :stop if @status == :run
      wakeup!
      @control&.stop true
    end

    def halt
      @status = :halt
      wakeup!
    end

    def reload_worker_directory
      dir = @launcher.restart_dir
      log "+ Changing to #{dir}"
      Dir.chdir dir
    end

    # Inside of a child process, this will return all zeroes, as @workers is only populated in
    # the master process.  Calling this also resets stat 'max' values to zero.
    # @!attribute [r] stats
    # @return [Hash]

    def stats
      old_worker_count = @workers.count { |w| w.phase != @phase }
      worker_status = @workers.map do |w|
        w.reset_max
        {
          started_at: utc_iso8601(w.started_at),
          pid: w.pid,
          index: w.index,
          phase: w.phase,
          booted: w.booted?,
          last_checkin: utc_iso8601(w.last_checkin),
          last_status: w.last_status,
        }
      end
      {
        started_at: utc_iso8601(@started_at),
        workers: @workers.size,
        phase: @phase,
        booted_workers: worker_status.count { |w| w[:booted] },
        old_workers: old_worker_count,
        worker_status: worker_status,
      }.merge(super)
    end

    # Non-resetting snapshot of cluster activity for the built-in idle_timeout plugin.
    # @api private
    def idle_stats
      workers = @workers.dup
      old_worker_count = workers.count { |w| w.phase != @phase }
      worker_status = workers.map do |w|
        {
          pid: w.pid,
          booted: w.booted?,
          last_checkin_monotonic: w.last_checkin_monotonic,
          last_status: w.last_status,
        }
      end
      {
        workers: workers.size,
        booted_workers: worker_status.count { |w| w[:booted] },
        old_workers: old_worker_count,
        worker_status: worker_status,
      }
    end

    def preload?
      @options[:preload_app]
    end

    def refork?
      @options[:fork_worker] || @options[:mold_worker]
    end

    # @version 5.0.0
    def fork_worker!
      if (worker = worker_at 0)
        worker.phase = @phase + 1
      end
      phased_restart(true)
    end

    def mold_worker!
      phased_restart(true)
    end

    # We do this in a separate method to keep the lambda scope
    # of the signals handlers as small as possible.
    def setup_signals
      if @options[:fork_worker]
        Signal.trap "SIGURG" do
          fork_worker!
        end

        # Auto-fork after the specified number of requests.
        if (fork_requests = @options[:fork_worker].to_i) > 0
          @events.register(:ping!) do |w|
            fork_worker! if w.index == 0 &&
              w.phase == 0 &&
              w.last_status[:requests_count] >= fork_requests
          end
        end
      end

      if @options[:mold_worker]
        Signal.trap "SIGURG" do
          mold_worker!
        end

        @events.register(:ping!) do |w|
          threshold = @options[:mold_worker][@mold_threshold_index]
          next unless threshold &&
            !w.mold? &&
            !@pending_phased_restart &&
            w.last_status[:requests_count] >= threshold &&
            all_workers_in_phase?

          @mold_threshold_index += 1
          mold_worker!
        end
      end

      Signal.trap "SIGCHLD" do
        wakeup!
      end

      Signal.trap "TTIN" do
        @options[:workers] += 1
        wakeup!
      end

      Signal.trap "TTOU" do
        @options[:workers] -= 1 if @options[:workers] >= 2
        wakeup!
      end

      master_pid = Process.pid

      Signal.trap "SIGTERM" do
        # The worker installs their own SIGTERM when booted.
        # Until then, this is run by the worker and the worker
        # should just exit if they get it.
        if Process.pid != master_pid
          log "Early termination of worker"
          exit! 0
        else
          @launcher.binder.close_listeners

          stop_workers
          stop_control
          @launcher.close_binder_listeners
          stop
          @events.fire_after_stopped!
          raise(SignalException, "SIGTERM") if @options[:raise_exception_on_sigterm]
          exit 0 # Clean exit, workers were stopped
        end
      end
    end

    def run
      @status = :run

      output_header "cluster"

      # This is aligned with the output from Runner, see Runner#output_header
      log "*      Workers: #{@options[:workers]}"

      if preload?
        # Threads explicitly marked as fork safe will be ignored. Used in Rails,
        # but may be used by anyone.
        fork_safe = ->(t) { t.thread_variable_get(:fork_safe) }

        before = Thread.list.reject(&fork_safe)

        log "*     Restarts: (\u2714) hot (\u2716) phased (#{refork? ? "\u2714" : "\u2716"}) refork"
        log "* Preloading application"
        load_and_bind

        after = Thread.list.reject(&fork_safe)

        if after.size > before.size
          threads = (after - before)
          log "! WARNING: Detected #{after.size-before.size} Thread(s) started in app boot:"
          threads.each do |t|
            log "! #{t.inspect} - #{t.backtrace ? t.backtrace.first : ''}"
          end
        end
      else
        log "*     Restarts: (\u2714) hot (\u2714) phased (#{refork? ? "\u2714" : "\u2716"}) refork"

        unless @config.app_configured?
          error "No application configured, nothing to run"
          exit 1
        end

        @launcher.binder.parse @options[:binds]
      end

      read, @wakeup = Puma::Util.pipe

      setup_signals

      # Used by the workers to detect if the master process dies.
      # If select says that @check_pipe is ready, it's because the
      # master has exited and @suicide_pipe has been automatically
      # closed.
      #
      @check_pipe, @suicide_pipe = Puma::Util.pipe

      # Separate pipe used by worker 0 to receive commands to
      # fork new worker processes.
      @fork_pipe, @fork_writer = Puma::Util.pipe

      log "Use Ctrl-C to stop"

      warn_ruby_mn_threads
      warn_unsupported_rack
      single_worker_warning

      redirect_io

      Plugins.fire_background

      @launcher.write_state

      start_control

      @master_read, @worker_write = read, @wakeup

      @options[:worker_write] = @worker_write

      @config.run_hooks(:before_fork, nil, @log_writer)

      # Reparent workers to the master if their mold exits.
      Puma.enable_child_subreaper if @options[:mold_worker]

      spawn_workers

      Signal.trap "SIGINT" do
        stop
      end

      begin
        booted = false
        in_phased_restart = false

        while @status == :run
          begin
            if @pending_phased_restart && prepare_phased_restart
              start_phased_restart(@pending_phased_restart == :refork)

              in_phased_restart = @pending_phased_restart
              @pending_phased_restart = false
            end

            check_workers(in_phased_restart == :refork)

            if read.wait_readable([0, @next_check - Process.clock_gettime(Process::CLOCK_MONOTONIC)].max)
              req = read.read_nonblock(1)
              next unless req

              if req == PIPE_WAKEUP
                @next_check = Process.clock_gettime(Process::CLOCK_MONOTONIC)
                next
              end

              result = read.gets
              pid = result.to_i
              w = (@workers + molds).find { |x| x.pid == pid }

              if !w && (req == PIPE_BOOT || req == PIPE_FORK)
                pid, idx = result.split(':').map(&:to_i)
                w = worker_at idx
                if w && w.pid.nil?
                  w.pid = pid
                else
                  w = nil
                  begin
                    Process.kill "KILL", pid
                  rescue Errno::ESRCH
                  end
                end
              end

              if w
                case req
                when PIPE_BOOT
                  w.boot!
                  log "- Worker #{w.index} (PID: #{pid}) booted in #{w.uptime.round(2)}s, phase: #{w.phase}"
                  @next_check = Process.clock_gettime(Process::CLOCK_MONOTONIC)
                when PIPE_EXTERNAL_TERM
                  # external term, see worker method, Signal.trap "SIGTERM"
                  w.term!
                when PIPE_TERM
                  w.term unless w.term?
                when PIPE_PING
                  status = result.sub(/^\d+/,'').chomp
                  w.ping!(status)
                  @events.fire(:ping!, w)

                  if in_phased_restart && @options[:fork_worker] && w0 = worker_at(0)
                    w0.ping!(status)
                    @events.fire(:ping!, w0)
                  end

                  if !booted && !@workers.empty? && @workers.none? {|worker| worker.last_status.empty?}
                    @events.fire_after_booted!
                    debug_loaded_extensions("Loaded Extensions - master:") if @log_writer.debug?
                    booted = true
                  end
                when PIPE_MOLD
                  activate_mold(w)
                  @next_check = Process.clock_gettime(Process::CLOCK_MONOTONIC)
                end
              else
                log "! Out-of-sync worker list, no #{pid} worker"
              end
            end

            if in_phased_restart && @workers.size == @options[:workers] && all_workers_booted? && all_workers_in_phase?
              @retired_molds.each(&:term)
              @events.fire_after_booted!
              debug_loaded_extensions("Loaded Extensions - master:") if @log_writer.debug?
              in_phased_restart = false
            end
          rescue Interrupt
            @status = :stop
          end
        end

        stop_workers unless @status == :halt
      ensure
        @check_pipe.close
        @suicide_pipe.close
        read.close
        @wakeup.close
      end
    end

    private

    def single_worker_warning
      return if @options[:workers] != 1 || @options[:silence_single_worker_warning]

      log "! WARNING: Detected running cluster mode with 1 worker."
      log "! Running Puma in cluster mode with a single worker is often a misconfiguration."
      log "! Consider running Puma in single-mode (workers = 0) in order to reduce memory overhead."
      log "! Set the `silence_single_worker_warning` option to silence this warning message."
    end

    # loops thru @workers, removing workers that exited, and calling
    # `#term` if needed
    def wait_workers
      # Reap all children, known workers or otherwise.
      # If puma has PID 1, as it's common in containerized environments,
      # then it's responsible for reaping orphaned processes, so we must reap
      # all our dead children, regardless of whether they are workers we spawned
      # or some reattached processes.
      reaped_children = {}
      loop do
        begin
          pid, status = Process.wait2(-1, Process::WNOHANG)
          break unless pid
          reaped_children[pid] = status
        rescue Errno::ECHILD
          break
        end
      end

      fork_worker_exited = false
      @workers.reject! do |w|
        next w.term? if w.pid.nil?

        status = reap(w, reaped_children)
        fork_worker_exited = true if status && @options[:fork_worker] && w.index == 0
        if status.is_a?(Process::Status)
          w.process_status = status
          @config.run_hooks(:after_worker_shutdown, w, @log_writer)
        end
        status
      end

      clear_pending_workers if fork_worker_exited
      @promoted_mold = nil if @promoted_mold && reap(@promoted_mold, reaped_children)
      if @mold && reap(@mold, reaped_children)
        @mold = nil
        clear_pending_workers
      end
      @retired_molds.reject! { |m| reap(m, reaped_children) }

      # Log unknown children
      reaped_children.each do |pid, status|
        log "! reaped unknown child process pid=#{pid} status=#{status}"
      end
    end

    def clear_pending_workers
      @workers.reject! { |w| w.pid.nil? }
      while @fork_pipe.read_nonblock(4096, exception: false).is_a?(String)
      end
    end

    # Returns the process status once the process has exited, true if it has
    # exited but its status cannot be collected, or nil if it is still running.
    def reap(handle, reaped_children)
      # We may need to check the PID individually because:
      # 1. From Ruby versions 2.6 to 3.2, `Process.detach` can prevent or delay
      #    `Process.wait2(-1)` from detecting a terminated process: https://bugs.ruby-lang.org/issues/19837.
      # 2. When `fork_worker` or `mold_worker` is enabled, some workers may not be direct children,
      #    but grandchildren. Because of this they won't be reaped by `Process.wait2(-1)`.
      status = reaped_children.delete(handle.pid) || Process.wait2(handle.pid, Process::WNOHANG)&.last
      handle.term if !status && handle.term?
      status
    rescue Errno::ECHILD
      begin
        Process.kill(0, handle.pid)
        # child still alive but has another parent (e.g., using fork_worker)
        handle.term if handle.term?
        nil
      rescue Errno::ESRCH, Errno::EPERM
        true # child is already terminated
      end
    end

    def molds
      [@promoted_mold, @mold, *@retired_molds].compact
    end

    # Returns true once workers can be restarted. With `mold_worker`, a refork
    # first promotes a new mold and waits for it, while a phased restart
    # spawns a fresh initial mold when `preload_app!` is disabled (or retires
    # molds when preloading).
    def prepare_phased_restart
      return true unless @options[:mold_worker]

      if @pending_phased_restart != :refork
        if preload?
          retire_molds
          @mold_ready = false
          @mold_threshold_index = 0
          true
        elsif @mold_ready
          @mold_ready = false
          @mold_threshold_index = 0
          true
        else
          unless @promoted_mold
            dir = @launcher.restart_dir
            log "+ Changing to #{dir}"
            Dir.chdir dir
            spawn_initial_mold
          end
          false
        end
      elsif @mold_ready
        @mold_ready = false
        true
      else
        promote_mold unless @promoted_mold
        false
      end
    end

    def spawn_initial_mold
      return if @promoted_mold

      master = Process.pid
      log "- Spawning initial mold"
      pid = fork { worker(0, master, mold: true) }
      @promoted_mold = WorkerHandle.new(0, pid, @phase, @options)
      @promoted_mold.mark_as_mold!
    end

    def promote_mold
      candidate = @workers.select { |w| w.booted? && !w.term? }
        .max_by { |w| w.last_status[:requests_count].to_i }
      return unless candidate

      log "- Promoting worker #{candidate.index} (PID: #{candidate.pid}) to mold"
      @workers.delete candidate
      @promoted_mold = candidate
      candidate.mold!
    end

    def activate_mold(mold)
      return unless mold == @promoted_mold

      mold.boot! unless mold.booted?
      log "- Mold (PID: #{mold.pid}) ready"
      @promoted_mold = nil
      retire_molds
      @mold = mold
      @mold_ready = true if @pending_phased_restart
    end

    # A promoted mold has forked no workers, so it is stopped now. An active
    # mold stops forking, and is stopped once the restart completes.
    def retire_molds
      @promoted_mold&.term
      @mold&.retire!
      @retired_molds.concat [@promoted_mold, @mold].compact
      @promoted_mold = nil
      @mold = nil
    end

    # @version 5.0.0
    def timeout_workers
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      (@workers + molds).each do |w|
        if !w.term? && w.ping_timeout <= now
          details = if w.booted?
                      "(Worker #{w.index} failed to check in within #{@options[:worker_timeout]} seconds)"
                    else
                      "(Worker #{w.index} failed to boot within #{@options[:worker_boot_timeout]} seconds)"
                    end
          log "! Terminating timed out worker #{details}: #{w.pid}"
          w.kill
        end
      end
    end
  end
end
