# frozen_string_literal: true

require_relative 'detect'

module Puma
  class UnsupportedBackend < StandardError; end

  # Monitors a collection of IO objects, calling a block whenever
  # any monitored object either receives data or times out, or when the Reactor shuts down.
  #
  # When `Puma::NativeSelector` is available and backend is `:auto`, uses direct
  # kqueue/epoll one-shot registration for zero wakeup-pipe overhead in steady state.
  # Otherwise falls back to nio4r (`NIO::Selector`).
  #
  # This class additionally tracks a timeout for every added object,
  # and wakes up any object when its timeout elapses.
  class Reactor

    # @!attribute [rw] reactor_max
    #   Maximum number of clients in the selector.  Reset with calls to `Server.stats`.
    attr_accessor :reactor_max
    attr_reader :reactor_size

    # Create a new Reactor to monitor IO objects added by #add.
    # The provided block will be invoked when an IO has data available to read,
    # its timeout elapses, or when the Reactor shuts down.
    def initialize(backend, on_batch_done: nil, &block)
      @timeouts = {}.compare_by_identity
      @timeout_queue = []
      @timeout_head = 0
      @early_timeouts = {}.compare_by_identity
      @early_queue = []
      @early_head = 0
      @earliest = nil
      @early_earliest = nil
      @last_timeout_at = 0.0
      @early_last_timeout_at = 0.0
      @needs_early_sort = false
      @block = block
      @on_batch_done = on_batch_done
      @reactor_size = 0
      @reactor_max = 0

      # Keep nio4r loaded lazily inside worker processes (preserving worker gem
      # independence on phased restarts) even when NativeSelector is selected.
      require 'nio'

      if backend == :auto && defined?(Puma::NativeSelector)
        @native_selector = Puma::NativeSelector.new
        @selector = nil
        @input = nil
        @mutex = Mutex.new
        @shutdown = false
        @sleeping = false
        @next_wakeup_at = nil
      else
        require 'nio'
        valid_backends = [:auto, *::NIO::Selector.backends]
        unless valid_backends.include?(backend)
          raise ArgumentError.new("unsupported IO selector backend: #{backend} (available backends: #{valid_backends.join(', ')})")
        end

        @native_selector = nil
        @selector = ::NIO::Selector.new(NIO::Selector.backends.delete(backend))
        @input = Queue.new
        @wakeup_pending = false
      end
    end

    # Run the internal select loop, using a background thread by default.
    def run(background=true)
      if background
        @thread = Thread.new do
          Puma.set_thread_name "reactor"
          select_loop
        end
      else
        select_loop
      end
    end

    # Add a new client to monitor.
    # The object must respond to #timeout and #timeout_at.
    # Returns false if the reactor is already shut down.
    def add(client)
      return add_native(client) if @native_selector

      @input << client
      if Puma::IS_MRI
        unless @wakeup_pending
          @wakeup_pending = true
          @selector.wakeup
        end
      else
        @selector.wakeup
      end
      true
    rescue ClosedQueueError, IOError # Ignore if selector is already closed
      false
    end

    # Shutdown the reactor, blocking until the background thread is finished.
    def shutdown
      if @native_selector
        @mutex.synchronize do
          return if @shutdown
          @shutdown = true
        end
        @native_selector.wakeup
        @thread&.join
        return
      end

      @input.close
      begin
        @selector.wakeup
      rescue IOError # Ignore if selector is already closed
      end
      @thread&.join
    end

    private

    def add_native(client)
      return false if @shutdown

      need_wakeup = false
      @mutex.synchronize do
        return false if @shutdown
        return true unless client.io_ok?

        res = @native_selector.arm(client, client.to_io, client.write_pending?)
        return true unless res == true

        t_at = client.timeout_at
        insert_timeout_at(client, t_at)
        @reactor_size += 1
        @reactor_max = @reactor_size if @reactor_max < @reactor_size

        if @sleeping && (@next_wakeup_at.nil? || t_at < @next_wakeup_at)
          need_wakeup = true
        end
      end

      @native_selector.wakeup if need_wakeup
      true
    rescue IOError, ArgumentError
      true
    end

    def select_loop
      return select_loop_native if @native_selector

      select_loop_nio
    end

    def select_loop_native
      ready_buf = []
      timed_out = []
      rearm_buf = []

      begin
        loop do
          timeout = nil
          @mutex.synchronize do
            next if @shutdown

            now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            next_at = next_deadline_locked
            if next_at
              rem = next_at - now
              timeout = rem > 0 ? rem : 0.0
              @next_wakeup_at = next_at
            else
              timeout = nil
              @next_wakeup_at = nil
            end
            @sleeping = true
          end

          break if @shutdown

          ready_buf.clear
          @native_selector.select_ready(timeout, ready_buf)

          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          timed_out.clear

          @mutex.synchronize do
            @sleeping = false
            @next_wakeup_at = nil

            unless ready_buf.empty?
              ready_buf.each do |client|
                @reactor_size -= 1 if delete_timeout(client)
              end
            end

            collect_expired_locked(@early_timeouts, now, timed_out) unless @early_timeouts.empty?
            collect_expired_locked(@timeouts, now, timed_out) unless @timeouts.empty?

            unless timed_out.empty?
              timed_out.each do |client|
                @native_selector.disarm(client.to_io)
                @reactor_size -= 1
              end
            end
          end

          rearm_buf.clear
          unless ready_buf.empty?
            ready_buf.each do |client|
              rearm_buf << client unless invoke_wake_block(client)
            end
          end

          unless timed_out.empty?
            timed_out.each do |client|
              rearm_buf << client unless invoke_wake_block(client)
            end
          end

          @on_batch_done&.call

          unless rearm_buf.empty?
            @mutex.synchronize do
              rearm_buf.each do |client|
                if @shutdown
                  insert_timeout(client)
                  @reactor_size += 1
                  @reactor_max = @reactor_size if @reactor_max < @reactor_size
                elsif client.io_ok?
                  if @native_selector.arm(client, client.to_io, client.write_pending?) == true
                    insert_timeout(client)
                    @reactor_size += 1
                    @reactor_max = @reactor_size if @reactor_max < @reactor_size
                  end
                end
              end
            end
          end
        end
      rescue StandardError => e
        STDERR.puts "Error in reactor loop escaped: #{e.message} (#{e.class})\n#{e.backtrace.join("\n")}"
        retry
      end

      remaining = nil
      @mutex.synchronize do
        @sleeping = false
        @native_selector.drain_all
        remaining = @early_timeouts.keys
        remaining.concat(@timeouts.keys)
        @early_timeouts.clear
        @early_queue.clear
        @early_head = 0
        @timeouts.clear
        @timeout_queue.clear
        @timeout_head = 0
        @earliest = nil
        @early_earliest = nil
        @last_timeout_at = 0.0
        @early_last_timeout_at = 0.0
        @needs_early_sort = false
        @reactor_size = 0
      end

      remaining.each { |c| invoke_wake_block(c) }
      @on_batch_done&.call
      @native_selector.close
    end

    def invoke_wake_block(client)
      @block.call(client)
    rescue StandardError => e
      STDERR.puts "Error in reactor loop escaped: #{e.message} (#{e.class})"
      STDERR.puts e.backtrace
      false
    end

    def next_deadline_locked
      earliest = first_timeout
      early_earliest = first_early_timeout

      if @needs_early_sort ||
         (earliest && @timeouts[earliest] < earliest.timeout_at) ||
         (early_earliest && @early_timeouts[early_earliest] < early_earliest.timeout_at)
        if !@needs_early_sort && early_earliest.nil? && @timeouts.size == 1
          new_t = earliest.timeout_at
          @timeouts[earliest] = @last_timeout_at = new_t
          @timeout_queue.clear
          @timeout_head = 0
          @timeout_queue << earliest << new_t
        else
          requeue_moved_timeouts
          earliest = first_timeout
          early_earliest = first_early_timeout
        end
      end

      if early_earliest
        t1 = earliest&.timeout_at
        t2 = early_earliest.timeout_at
        t1 && t1 < t2 ? t1 : t2
      else
        earliest&.timeout_at
      end
    end

    def collect_expired_locked(map, now, timed_out)
      is_main = map.equal?(@timeouts)
      if !is_main && @needs_early_sort
        sort_early_timeouts!
      end

      earliest = is_main ? first_timeout : first_early_timeout
      return unless earliest && earliest.timeout_at <= now

      queue = is_main ? @timeout_queue : @early_queue
      head = is_main ? @timeout_head : @early_head
      len = queue.size

      next_earliest = nil
      while head < len
        c = queue[head]
        ts = queue[head + 1]
        if map[c] == ts
          if c.timeout_at > now
            next_earliest = c
            break
          end
          map.delete(c)
          timed_out << c
        end
        queue[head] = nil
        queue[head + 1] = nil
        head += 2
      end

      if map.empty?
        queue.clear
        head = 0
        next_earliest = nil
        if is_main
          @last_timeout_at = 0.0
        else
          @early_last_timeout_at = 0.0
        end
      end

      if is_main
        @timeout_head = head
        @earliest = next_earliest
      else
        @early_head = head
        @early_earliest = next_earliest
      end
    end

    def first_timeout
      return @earliest if @earliest
      return nil if @timeouts.empty?

      queue = @timeout_queue
      head = @timeout_head
      len = queue.size
      timeouts = @timeouts
      while head < len
        c = queue[head]
        ts = queue[head + 1]
        if timeouts[c] == ts
          @timeout_head = head
          compact_queue(queue, head, timeouts, true) if head >= 1024 && head * 2 >= len
          return @earliest = c
        end
        queue[head] = nil
        queue[head + 1] = nil
        head += 2
      end
      queue.clear
      @timeout_head = 0
      nil
    end

    def first_early_timeout
      return @early_earliest if @early_earliest
      return nil if @early_timeouts.empty?

      queue = @early_queue
      head = @early_head
      len = queue.size
      timeouts = @early_timeouts
      while head < len
        c = queue[head]
        ts = queue[head + 1]
        if timeouts[c] == ts
          @early_head = head
          compact_queue(queue, head, timeouts, false) if head >= 1024 && head * 2 >= len
          return @early_earliest = c
        end
        queue[head] = nil
        queue[head + 1] = nil
        head += 2
      end
      queue.clear
      @early_head = 0
      nil
    end

    def compact_queue(queue, head, timeouts, is_main)
      len = queue.size
      write_idx = 0
      while head < len
        c = queue[head]
        ts = queue[head + 1]
        if timeouts[c] == ts
          queue[write_idx] = c
          queue[write_idx + 1] = ts
          write_idx += 2
        end
        head += 2
      end
      queue.pop while queue.size > write_idx
      if is_main
        @timeout_head = 0
      else
        @early_head = 0
      end
    end

    def select_loop_nio
      timed_out = []
      begin
        until @input.closed? && @input.empty?
          loop do
            @wakeup_pending = false
            break if @input.empty?
            until @input.empty?
              client = @input.pop
              register(client) if client.io_ok?
            end
            sort_early_timeouts! if @needs_early_sort
          end

          break if @input.closed?

          earliest = first_timeout
          early_earliest = first_early_timeout

          if @needs_early_sort ||
             (earliest && @timeouts[earliest] < earliest.timeout_at) ||
             (early_earliest && @early_timeouts[early_earliest] < early_earliest.timeout_at)
            if !@needs_early_sort && early_earliest.nil? && @timeouts.size == 1
              new_t = earliest.timeout_at
              @timeouts[earliest] = @last_timeout_at = new_t
              @timeout_queue.clear
              @timeout_head = 0
              @timeout_queue << earliest << new_t
            else
              requeue_moved_timeouts
              earliest = first_timeout
              early_earliest = first_early_timeout
            end
          end

          # Wakeup any registered object that receives incoming data.
          # Block until the earliest timeout or Selector#wakeup is called.
          timeout = if early_earliest || earliest
            now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            next_at = if early_earliest
              t1 = earliest&.timeout_at
              t2 = early_earliest.timeout_at
              t1 && t1 < t2 ? t1 : t2
            else
              earliest.timeout_at
            end
            rem = next_at - now
            rem > 0 ? rem : 0.0
          end

          @selector.select(timeout) do |monitor|
            monitor.interests = interests(monitor.value) unless wakeup!(monitor.value)
          end

          # Wakeup all objects that timed out.
          if !@early_timeouts.empty? || !@timeouts.empty?
            now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            unless @early_timeouts.empty?
              e = first_early_timeout
              expire_timeouts(@early_timeouts, now, timed_out) if e && e.timeout_at <= now
            end
            unless @timeouts.empty?
              e = first_timeout
              expire_timeouts(@timeouts, now, timed_out) if e && e.timeout_at <= now
            end
          end

          @on_batch_done&.call
        end
      rescue StandardError => e
        STDERR.puts "Error in reactor loop escaped: #{e.message} (#{e.class})"
        STDERR.puts e.backtrace

        retry
      end

      # Wakeup all remaining objects on shutdown.
      @early_timeouts.each_key(&@block)
      @timeouts.each_key(&@block)
      @on_batch_done&.call
      @selector.close
    end

    def expire_timeouts(map, now, timed_out)
      timed_out.clear
      is_main = map.equal?(@timeouts)
      queue = is_main ? @timeout_queue : @early_queue
      head = is_main ? @timeout_head : @early_head
      len = queue.size
      while head < len
        c = queue[head]
        ts = queue[head + 1]
        if map[c] == ts
          break if c.timeout_at > now
          timed_out << c
        end
        head += 2
      end
      timed_out.each { |client| wakeup!(client) }
      is_main ? first_timeout : first_early_timeout
    end

    # Start monitoring the object.
    def register(client)
      @selector.register(client.to_io, interests(client)).value = client
      @reactor_size += 1
      @reactor_max = @reactor_size if @reactor_max < @reactor_size
      insert_timeout(client)
    rescue ArgumentError
      # unreadable clients raise error when processed by NIO
    end

    def insert_timeout(client)
      insert_timeout_at(client, client.timeout_at)
    end

    def insert_timeout_at(client, t_at)
      if @timeouts.empty? || t_at >= @last_timeout_at
        @earliest = client if @timeouts.empty?
        @last_timeout_at = t_at
        @timeouts[client] = t_at
        @timeout_queue << client << t_at
      else
        if @early_timeouts.empty?
          @early_earliest = client
          @early_last_timeout_at = t_at
        elsif t_at < @early_last_timeout_at
          @needs_early_sort = true
        else
          @early_last_timeout_at = t_at
        end
        @early_timeouts[client] = t_at
        @early_queue << client << t_at
      end
    end

    def delete_timeout(client)
      if @timeouts.delete(client)
        if @timeouts.empty?
          @earliest = nil
          @last_timeout_at = 0.0
          @timeout_queue.clear
          @timeout_head = 0
        elsif @earliest.equal?(client)
          @earliest = nil
        end
        true
      elsif @early_timeouts.delete(client)
        if @early_timeouts.empty?
          @early_earliest = nil
          @early_last_timeout_at = 0.0
          @early_queue.clear
          @early_head = 0
        elsif @early_earliest.equal?(client)
          @early_earliest = nil
        end
        true
      else
        false
      end
    end

    def sort_early_timeouts!
      sorted = @early_timeouts.sort_by { |_client, t_at| t_at }
      @early_timeouts.clear
      @early_queue.clear
      @early_head = 0
      sorted.each do |c, t_at|
        @early_timeouts[c] = t_at
        @early_queue << c << t_at
      end
      @early_earliest = sorted.first&.first
      @early_last_timeout_at = sorted.last&.last || 0.0
      @needs_early_sort = false
    end

    def interests(client)
      client.write_pending? ? :w : :r
    end

    # 'Wake up' a monitored object by calling the provided block.
    # Stop monitoring the object if the block returns `true`.
    def wakeup!(client)
      if @block.call client
        @selector.deregister client.to_io
        @reactor_size -= 1
        delete_timeout(client)
        true
      else
        queued_at = @timeouts[client] || @early_timeouts[client]
        if queued_at && client.timeout_at < queued_at
          delete_timeout(client)
          insert_timeout(client)
          sort_early_timeouts! if @needs_early_sort
        end
        false
      end
    end

    # Timeouts are ordered by the timeout each client had when it was queued.
    # Timeouts that moved earlier are requeued in `wakeup!`. Timeouts that moved
    # later are requeued here, once the client reaches the front of its lane.
    def requeue_moved_timeouts
      sort_early_timeouts! if @needs_early_sort

      unless @timeouts.empty?
        while (client = first_timeout) && @timeouts[client] < client.timeout_at
          delete_timeout(client)
          insert_timeout(client)
          break if @timeouts.empty?
        end
      end

      unless @early_timeouts.empty?
        while (client = first_early_timeout) && @early_timeouts[client] < client.timeout_at
          delete_timeout(client)
          insert_timeout(client)
          break if @early_timeouts.empty?
        end
        sort_early_timeouts! if @needs_early_sort
      end
    end
  end
end
