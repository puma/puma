# frozen_string_literal: true

require_relative 'detect'
require_relative 'server_plugin_control'

module Puma

  Thread.attr_accessor(:puma_server, :puma_with_force_shutdown)

  # Internal Docs for A simple thread pool management object.
  #
  # Each Puma "worker" has a thread pool to process requests.
  #
  # First a connection to a client is made in `Puma::Server`. It is wrapped in a
  # `Puma::Client` instance and then passed to the `Puma::Reactor` to ensure
  # the whole request is buffered into memory. Once the request is ready, it is passed into
  # a thread pool via the `Puma::ThreadPool#<<` operator where it is stored in a `@todo` array.
  #
  # Each thread in the pool has an internal loop where it pulls a request from the `@todo` array
  # and processes it.
  class ThreadPool
    class ForceShutdown < RuntimeError
    end

    class ProcessorThread
      attr_accessor :thread
      attr_writer :marked_as_io_thread
      attr_reader :mark_as_io_bound_proc

      def initialize(pool)
        @pool = pool
        @thread = nil
        @marked_as_io_thread = false
        @mark_as_io_bound_proc = -> { mark_as_io_thread! }
      end

      def mark_as_io_thread!
        unless @marked_as_io_thread
          @pool.mark_processor_as_io_thread(self)
        end
      end

      def marked_as_io_thread?
        @marked_as_io_thread
      end

      def puma_with_force_shutdown
        @thread.puma_with_force_shutdown
      end

      def alive?
        @thread&.alive?
      end

      def join(...)
        @thread.join(...)
      end

      def kill(...)
        @thread.kill(...)
      end

      def [](key)
        @thread[key]
      end

      def raise(...)
        @thread.raise(...)
      end
    end

    # How long, after raising the ForceShutdown of a thread during
    # forced shutdown mode, to wait for the thread to try and finish
    # up its work before leaving the thread to die on the vine.
    SHUTDOWN_GRACE_TIME = 5 # seconds

    attr_reader :out_of_band_running

    # Maintain a minimum of +min+ and maximum of +max+ threads
    # in the pool.
    #
    # The block passed is the work that will be performed in each
    # thread.
    #
    def initialize(name, options = {}, server: nil, &block)
      @server = server

      @not_empty = ConditionVariable.new
      @not_full = ConditionVariable.new
      @mutex = Mutex.new
      @todo = []

      @backlog_max = 0
      @spawned = 0
      @waiting = 0
      @io_processors_count = 0
      @not_full_waiters = instance_of?(Puma::ThreadPool) ? 0 : 1

      @name = name
      @min = Integer(options[:min_threads])
      @max = Integer(options[:max_threads])
      @max_io_threads = Integer(options[:max_io_threads] || 0)

      # Not an 'exposed' option, options[:pool_shutdown_grace_time] is used in CI
      # to shorten @shutdown_grace_time from SHUTDOWN_GRACE_TIME. Parallel CI
      # makes stubbing constants difficult.
      @shutdown_grace_time = Float(options[:pool_shutdown_grace_time] || SHUTDOWN_GRACE_TIME)
      @shutdown_debug = options[:shutdown_debug]
      @block = block
      @out_of_band = options[:out_of_band]
      @has_out_of_band = !@out_of_band.nil? && !@out_of_band.empty?
      @out_of_band_running = false
      @out_of_band_condvar = ConditionVariable.new
      @before_thread_start = options[:before_thread_start]
      @before_thread_exit = options[:before_thread_exit]
      @reaping_time = options[:reaping_time]
      @auto_trim_time = options[:auto_trim_time]

      @shutdown = false

      @trim_requested = 0
      @out_of_band_pending = false

      @processors = []

      @auto_trim = nil
      @reaper = nil

      @mutex.synchronize do
        @not_full_waiters += 1
        begin
          @min.times do
            spawn_thread
            @not_full.wait(@mutex)
          end
        ensure
          @not_full_waiters -= 1
        end
      end

      @force_shutdown = false
      @shutdown_mutex = Mutex.new
    end

    attr_reader :spawned, :trim_requested, :waiting
    attr_accessor :min, :max

    # generate stats hash so as not to perform multiple locks
    # @return [Hash] hash containing stat info from ThreadPool
    def stats
      with_mutex do
        temp = @backlog_max
        @backlog_max = 0
        { backlog: @todo.size,
          running: @spawned,
          pool_capacity: pool_capacity,
          busy_threads: @spawned - @waiting + @todo.size,
          io_threads: @io_processors_count,
          backlog_max: temp
        }
      end
    end

    def reset_max
      with_mutex { @backlog_max = 0 }
    end

    # How many objects have yet to be processed by the pool?
    #
    def backlog
      with_mutex { @todo.size }
    end

    # Fast check whether the todo queue is empty (safe under MRI GVL).
    def backlog_empty?
      @todo.empty?
    end

    # The maximum size of the backlog
    #
    def backlog_max
      with_mutex { @backlog_max }
    end

    # @!attribute [r] pool_capacity
    def pool_capacity
      (waiting + (@max - spawned)).clamp(0, Float::INFINITY)
    end

    # @!attribute [r] busy_threads
    # @version 5.0.0
    if Puma::IS_MRI
      def busy_threads
        busy = @spawned - @waiting + @todo.size
        busy > 0 ? busy : 0
      end
    else
      def busy_threads
        with_mutex { @spawned - @waiting + @todo.size }
      end
    end

    # :nodoc:
    #
    # Must be called with @mutex held!
    #
    def spawn_thread
      @spawned += 1

      trigger_before_thread_start_hooks
      processor = ProcessorThread.new(self)
      processor.thread = Thread.new(processor, @spawned) do |processor, spawned|
        Puma.set_thread_name '%s tp %03i' % [@name, spawned]
        # Advertise server into the thread
        Thread.current.puma_server = @server

        todo  = @todo
        block = @block
        mutex = @mutex
        not_empty = @not_empty
        not_full = @not_full
        has_out_of_band = @has_out_of_band

        while true
          work = nil

          mutex.synchronize do
            if processor.marked_as_io_thread?
              if (@spawned - @io_processors_count) < @max
                # We're not at max processor threads, so the io thread can rejoin the normal population.
                processor.marked_as_io_thread = false
                @io_processors_count -= 1
              else
                # We're already at max threads, so we exit the extra io thread.
                trim_thread(processor)
              end
            end

            trim_thread_if_requested(processor)

            while todo.empty?
              # Thread trimming could be requested when process is idle, when
              # max was lowered, or during shutdown, hence we need to trim when
              # todo is empty.
              if @trim_requested > 0
                @trim_requested -= 1
                if @shutdown || @spawned > @min
                  trim_thread(processor)
                else
                  @trim_requested = 0
                end
              elsif !@shutdown && @spawned > @min && over_max_processors?
                trim_thread(processor)
              end

              @waiting += 1
              if has_out_of_band && @out_of_band_pending && trigger_out_of_band_hook
                @out_of_band_pending = false
              end
              not_full.signal if @not_full_waiters > 0
              begin
                not_empty.wait mutex
              ensure
                @waiting -= 1
              end
            end

            work = todo.shift
          end

          begin
            res = block.call(processor, work)
            @out_of_band_pending = true if has_out_of_band && res
          rescue Exception => e
            STDERR.puts "Error reached top of thread-pool: #{e.message} (#{e.class})"
          end
        end
      end

      @processors << processor

      processor
    end

    private :spawn_thread

    # :nodoc:
    #
    # Must be called with @mutex held, on a pool thread, between work items.
    #
    def trim_thread_if_requested(processor)
      return if @shutdown || @spawned <= @min || @spawned <= 1

      if @trim_requested > 0
        @trim_requested -= 1
        trim_thread(processor)
      elsif over_max_processors?
        trim_thread(processor)
      end
    end

    private :trim_thread_if_requested

    # :nodoc:
    #
    # Must be called with @mutex held, on the pool thread being trimmed.
    # Performs the trim bookkeeping and exits the current thread. Signals
    # not_full because the exit lowers busy_threads, which may unblock
    # threads waiting in wait_until_not_full.
    #
    def trim_thread(processor)
      @spawned -= 1
      @io_processors_count -= 1 if processor.marked_as_io_thread?
      @processors.delete(processor)
      @not_full.signal if @not_full_waiters > 0
      trigger_before_thread_exit_hooks
      Thread.exit
    end

    private :trim_thread

    def trigger_before_thread_start_hooks
      return unless @before_thread_start&.any?

      @before_thread_start.each do |b|
        begin
          b[:block].call(ServerPluginControl.new(@server))
        rescue Exception => e
          STDERR.puts "WARNING before_thread_start hook failed with exception (#{e.class}) #{e.message}"
        end
      end
      nil
    end

    private :trigger_before_thread_start_hooks

    def trigger_before_thread_exit_hooks
      return unless @before_thread_exit&.any?

      @before_thread_exit.each do |b|
        begin
          b[:block].call
        rescue Exception => e
          STDERR.puts "WARNING before_thread_exit hook failed with exception (#{e.class}) #{e.message}"
        end
      end
      nil
    end

    private :trigger_before_thread_exit_hooks

    # @version 5.0.0
    def trigger_out_of_band_hook
      return false unless @has_out_of_band

      # we execute on idle hook when all threads are free
      return false unless @spawned == @waiting

      begin
        @out_of_band_running = true
        @out_of_band.each { |b| b[:block].call }
        true
      rescue Exception => e
        STDERR.puts "Exception calling out_of_band_hook: #{e.message} (#{e.class})"
        true
      ensure
        @out_of_band_running = false
        @out_of_band_condvar.broadcast
      end
    end

    private :trigger_out_of_band_hook

    def wait_while_out_of_band_running
      return unless @out_of_band_running

      with_mutex do
        @out_of_band_condvar.wait(@mutex) while @out_of_band_running
      end
    end

    def wait_until_not_full
      with_mutex do
        @not_full_waiters += 1
        begin
          while true
            return if @shutdown
            io_threads = @io_processors_count < @max_io_threads ? @io_processors_count : @max_io_threads
            return if (@spawned - @waiting + @todo.size) < @max + io_threads

            @not_full.wait @mutex
          end
        ensure
          @not_full_waiters -= 1
        end
      end
    end

    # @version 5.0.0
    def with_mutex
      if @mutex.owned?
        yield
      else
        @mutex.synchronize { yield }
      end
    end

    # :nodoc:
    #
    # Must be called with @mutex held!
    #
    def can_spawn_processor?
      normal_processors_delta < 0
    end

    # :nodoc:
    #
    # Must be called with @mutex held!
    #
    def over_max_processors?
      normal_processors_delta > 0
    end

    private :over_max_processors?

    def normal_processors_delta
      io_processors_count = @io_processors_count
      extra_io_processors_count = io_processors_count > @max_io_threads ? io_processors_count - @max_io_threads : 0
      (@spawned - io_processors_count) - (@max - extra_io_processors_count)
    end

    private :normal_processors_delta

    # Update the minimum and maximum number of threads in the pool.
    #
    # When +max+ is lowered below the current thread count, idle threads are
    # woken to exit immediately and busy threads exit between work items.
    # When +max+ is raised, threads waiting in +wait_until_not_full+ are woken.
    #
    def update_min_max(min, max)
      with_mutex do
        @min = min
        @max = max
        return if @shutdown

        max_trims = [@spawned - @min, 0].max
        @trim_requested = max_trims if @trim_requested > max_trims

        @not_empty.broadcast if over_max_processors?
        @not_full.broadcast if (@spawned - @waiting + @todo.size) < @max
      end
    end

    # Add +work+ to the todo list for a Thread to pickup and process.
    def <<(work)
      with_mutex do
        if @shutdown
          raise "Unable to add work while shutting down"
        end

        @todo << work
        t = @todo.size
        @backlog_max = t if t > @backlog_max

        if @waiting < t && can_spawn_processor?
          spawn_thread
        end

        @not_empty.signal if @waiting > 0
      end
      self
    end

    # Add an Array of work items to the todo list under a single mutex acquisition.
    def add_batch(works)
      return self if works.empty?

      with_mutex do
        if @shutdown
          raise "Unable to add work while shutting down"
        end

        @todo.concat(works)
        t = @todo.size
        @backlog_max = t if t > @backlog_max

        need = t - @waiting
        while need > 0 && can_spawn_processor?
          spawn_thread
          need -= 1
        end

        if @waiting > 0
          n = works.size
          if n >= @waiting
            @not_empty.broadcast
          elsif n == 1
            @not_empty.signal
          else
            n.times { @not_empty.signal }
          end
        end
      end
      self
    end

    def mark_processor_as_io_thread(processor) # :nodoc:
      with_mutex do
        unless processor.marked_as_io_thread?
          processor.marked_as_io_thread = true
          @io_processors_count += 1
          if @waiting < @todo.size && can_spawn_processor?
            spawn_thread
          end
          @not_full.signal if @not_full_waiters > 0
        end
      end
    end

    def spawn_thread_if_needed # :nodoc:
      with_mutex do
        if @waiting < @todo.size && can_spawn_processor?
          spawn_thread
        end
        @not_full.signal if @not_full_waiters > 0
      end
    end

    # If there are any free threads in the pool, tell one to go ahead
    # and exit. If +force+ is true, then a trim request is requested
    # even if all threads are being utilized.
    #
    def trim(force=false)
      with_mutex do
        free = @waiting - @todo.size
        if (force or free > 0) and @spawned - @trim_requested > @min
          @trim_requested += 1
          @not_empty.signal
        end
      end
    end

    # If there are dead threads in the pool make them go away while decreasing
    # spawned counter so that new healthy threads could be created again.
    def reap
      with_mutex do
        @processors, dead_processors = @processors.partition(&:alive?)

        dead_processors.each do |processor|
          processor.kill
          @spawned -= 1
          @io_processors_count -= 1 if processor.marked_as_io_thread?
        end
      end
    end

    class Automaton
      def initialize(pool, timeout, thread_name, message)
        @pool = pool
        @timeout = timeout
        @thread_name = thread_name
        @message = message
        @running = false
      end

      def start!
        @running = true

        @thread = Thread.new do
          Puma.set_thread_name @thread_name
          while @running
            @pool.public_send(@message)
            sleep @timeout
          end
        end
      end

      def stop
        @running = false
        @thread.wakeup
      end
    end

    def auto_trim!(timeout=@auto_trim_time)
      @auto_trim = Automaton.new(self, timeout, "#{@name} tp trim", :trim)
      @auto_trim.start!
    end

    def auto_reap!(timeout=@reaping_time)
      @reaper = Automaton.new(self, timeout, "#{@name} tp reap", :reap)
      @reaper.start!
    end

    # Allows ThreadPool::ForceShutdown to be raised within the
    # provided block if the thread is forced to shutdown during execution.
    if Puma::IS_MRI
      def with_force_shutdown
        t = Thread.current
        t.puma_with_force_shutdown = true
        if @force_shutdown
          @shutdown_mutex.synchronize do
            raise ForceShutdown if @force_shutdown
          end
        end
        yield
      ensure
        t.puma_with_force_shutdown = false
      end
    else
      def with_force_shutdown
        t = Thread.current
        @shutdown_mutex.synchronize do
          raise ForceShutdown if @force_shutdown
          t.puma_with_force_shutdown = true
        end
        yield
      ensure
        t.puma_with_force_shutdown = false
      end
    end

    # Tell all threads in the pool to exit and wait for them to finish.
    # Wait +timeout+ seconds then raise +ForceShutdown+ in remaining threads.
    # Next, wait an extra +@shutdown_grace_time+ seconds then force-kill remaining
    # threads. Finally, wait 1 second for remaining threads to exit.
    #
    def shutdown(timeout)
      threads = with_mutex do
        @shutdown = true
        @trim_requested = @spawned
        @not_empty.broadcast
        @not_full.broadcast

        @auto_trim&.stop
        @reaper&.stop
        # dup processors so that we join them all safely
        @processors.dup
      end

      if @shutdown_debug == true
        shutdown_debug("Shutdown initiated")
      end

      if timeout == -1
        # Wait for threads to finish without force shutdown.
        threads.each(&:join)
      else
        join = ->(inner_timeout) do
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          threads.reject! do |t|
            remaining = inner_timeout - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start)
            remaining > 0 && t.join(remaining)
          end
        end

        # Wait +timeout+ seconds for threads to finish.
        join.call(timeout)
        if @shutdown_debug == :on_force && !threads.empty?
          shutdown_debug("Shutdown timeout exceeded")
        end

        # If threads are still running, raise ForceShutdown and wait to finish.
        @shutdown_mutex.synchronize do
          @force_shutdown = true
          threads.each do |t|
            t.raise ForceShutdown if t.puma_with_force_shutdown
          end
        end
        join.call(@shutdown_grace_time)
        if @shutdown_debug == :on_force && !threads.empty?
          shutdown_debug("Shutdown grace timeout exceeded")
        end

        # If threads are _still_ running, forcefully kill them and wait to finish.
        threads.each(&:kill)
        join.call(1)
      end

      @spawned = 0
      @io_processors_count = 0
      @processors = []
    end

    private

    def shutdown_debug(message)
      pid = Process.pid
      threads = Thread.list

      $stdout.syswrite "#{pid}: #{message}\n"
      $stdout.syswrite "#{pid}: === Begin thread backtrace dump ===\n"

      threads.each_with_index do |thread, index|
        $stdout.syswrite "#{pid}: Thread #{index + 1}/#{threads.size}: #{thread.inspect}\n"
        $stdout.syswrite "#{pid}: #{(thread.backtrace || []).join("\n#{pid}: ")}\n\n"
      end

      $stdout.syswrite "#{pid}: === End thread backtrace dump ===\n"
    end
  end
end
