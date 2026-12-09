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
      # Keep nio4r loaded lazily inside worker processes (preserving worker gem
      # independence on phased restarts) even when NativeSelector is selected.
      require 'nio'

      if backend == :auto && defined?(Puma::NativeSelector)
        native_selector = Puma::NativeSelector.new
        @selector = native_selector
        @input = Queue.new
      else
        valid_backends = [:auto, *::NIO::Selector.backends]
        unless valid_backends.include?(backend)
          raise ArgumentError.new("unsupported IO selector backend: #{backend} (available backends: #{valid_backends.join(', ')})")
        end

        native_selector = false
        @selector = ::NIO::Selector.new(NIO::Selector.backends.delete(backend))
        @input = Queue.new
      end

      # The hashes preserve deadline order and release clients on deletion.
      @timeouts = {}.compare_by_identity
      @early_timeouts = {}.compare_by_identity
      @earliest = nil
      @earliest_timeout_at = nil
      @early_earliest = nil
      @early_earliest_timeout_at = nil
      @last_timeout_at = 0.0
      @early_last_timeout_at = 0.0
      @needs_early_sort = false
      @block = block
      @reactor_size = 0
      @reactor_max = 0
      @on_batch_done = on_batch_done
      @native_selector = native_selector

      if native_selector
        @mutex = Mutex.new
        @shutdown = false
        @sleeping = false
        @next_wakeup_at = nil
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
      return add_native(client) if @selector.equal?(@native_selector)

      @input << client
      @selector.wakeup
      true
    rescue ClosedQueueError, IOError # Ignore if selector is already closed
      false
    end

    # Shutdown the reactor, blocking until the background thread is finished.
    def shutdown
      if @selector.equal?(@native_selector)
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
        return true if res == :duplicate
        return false unless res == true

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
      return select_loop_native if @selector.equal?(@native_selector)

      begin
        until @input.closed? && @input.empty?
          unless @earliest || @timeouts.empty?
            @timeouts.each { |k, v| @earliest = k; @earliest_timeout_at = v; break }
          end
          unless @early_earliest || @early_timeouts.empty?
            @early_timeouts.each { |k, v| @early_earliest = k; @early_earliest_timeout_at = v; break }
          end

          if @needs_early_sort ||
             (@earliest && @earliest_timeout_at < @earliest.timeout_at) ||
             (@early_earliest && @early_earliest_timeout_at < @early_earliest.timeout_at)
            if !@needs_early_sort && @early_earliest.nil? && @timeouts.size == 1
              @timeouts[@earliest] = @last_timeout_at = @earliest_timeout_at = @earliest.timeout_at
            else
              requeue_moved_timeouts
              unless @earliest || @timeouts.empty?
                @timeouts.each { |k, v| @earliest = k; @earliest_timeout_at = v; break }
              end
              unless @early_earliest || @early_timeouts.empty?
                @early_timeouts.each { |k, v| @early_earliest = k; @early_earliest_timeout_at = v; break }
              end
            end
          end

          # Wakeup any registered object that receives incoming data.
          # Block until the earliest timeout or Selector#wakeup is called.
          timeout = if @early_earliest
            t1 = @earliest&.timeout
            t2 = @early_earliest.timeout
            t1 && t1 < t2 ? t1 : t2
          else
            @earliest&.timeout
          end

          @selector.select(timeout) do |monitor|
            monitor.interests = interests(monitor.value) unless wakeup!(monitor.value)
          end

          # Wakeup all objects that timed out.
          unless @early_timeouts.empty?
            unless @early_earliest
              @early_timeouts.each { |k, v| @early_earliest = k; @early_earliest_timeout_at = v; break }
            end
            expire_timeouts(@early_timeouts) if @early_earliest.timeout == 0
          end
          unless @timeouts.empty?
            unless @earliest
              @timeouts.each { |k, v| @earliest = k; @earliest_timeout_at = v; break }
            end
            expire_timeouts(@timeouts) if @earliest.timeout == 0
          end

          @on_batch_done&.call

          unless @input.empty?
            begin
              client = @input.pop
              register(client) if client.io_ok?
            end until @input.empty?
            sort_early_timeouts! if @needs_early_sort
          end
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
            next_at = next_deadline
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
                @native_selector.disarm(client.to_io, client)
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
        @timeouts.clear
        @earliest = nil
        @earliest_timeout_at = nil
        @early_earliest = nil
        @early_earliest_timeout_at = nil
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

    def next_deadline
      earliest = first_timeout
      early_earliest = first_early_timeout

      if @needs_early_sort ||
         (earliest && @earliest_timeout_at < earliest.timeout_at) ||
         (early_earliest && @early_earliest_timeout_at < early_earliest.timeout_at)
        if !@needs_early_sort && early_earliest.nil? && @timeouts.size == 1
          @timeouts[earliest] = @last_timeout_at = @earliest_timeout_at = earliest.timeout_at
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

      next_earliest = nil
      next_earliest_at = nil
      map.each do |client, t_at|
        if client.timeout_at > now
          next_earliest = client
          next_earliest_at = t_at
          break
        end

        map.delete(client)
        timed_out << client
      end

      if is_main
        @earliest = next_earliest
        @earliest_timeout_at = next_earliest_at
        @last_timeout_at = 0.0 if map.empty?
      else
        @early_earliest = next_earliest
        @early_earliest_timeout_at = next_earliest_at
        @early_last_timeout_at = 0.0 if map.empty?
      end
    end

    def first_timeout
      return @earliest if @earliest
      return if @timeouts.empty?

      @timeouts.each do |client, t_at|
        @earliest = client
        @earliest_timeout_at = t_at
        break client
      end
    end

    def first_early_timeout
      return @early_earliest if @early_earliest
      return if @early_timeouts.empty?

      @early_timeouts.each do |client, t_at|
        @early_earliest = client
        @early_earliest_timeout_at = t_at
        break client
      end
    end

    def expire_timeouts(map)
      timed_out = []
      map.each_key do |client|
        break unless client.timeout == 0
        timed_out << client
      end
      timed_out.each { |client| wakeup!(client) }
      if map.equal?(@timeouts)
        @earliest = nil
        @earliest_timeout_at = nil
        @timeouts.each { |k, v| @earliest = k; @earliest_timeout_at = v; break } unless @timeouts.empty?
      else
        @early_earliest = nil
        @early_earliest_timeout_at = nil
        @early_timeouts.each { |k, v| @early_earliest = k; @early_earliest_timeout_at = v; break } unless @early_timeouts.empty?
      end
    end

    # Start monitoring the object.
    def register(client)
      @selector.register(client.to_io, client.write_pending? ? :w : :r).value = client
      @reactor_size += 1
      @reactor_max = @reactor_size if @reactor_max < @reactor_size
      t_at = client.timeout_at
      main_empty = @timeouts.empty?
      if main_empty || t_at >= @last_timeout_at
        if main_empty
          @earliest = client
          @earliest_timeout_at = t_at
        end
        @last_timeout_at = t_at
        @timeouts[client] = t_at
      else
        if @early_timeouts.empty?
          @early_earliest = client
          @early_earliest_timeout_at = t_at
          @early_last_timeout_at = t_at
        elsif t_at < @early_last_timeout_at
          @needs_early_sort = true
        else
          @early_last_timeout_at = t_at
        end
        @early_timeouts[client] = t_at
      end
    rescue ArgumentError
      # unreadable clients raise error when processed by NIO
    end

    def insert_timeout(client)
      insert_timeout_at(client, client.timeout_at)
    end

    def insert_timeout_at(client, t_at)
      main_empty = @timeouts.empty?
      if main_empty || t_at >= @last_timeout_at
        if main_empty
          @earliest = client
          @earliest_timeout_at = t_at
        end
        @last_timeout_at = t_at
        @timeouts[client] = t_at
      else
        if @early_timeouts.empty?
          @early_earliest = client
          @early_earliest_timeout_at = t_at
          @early_last_timeout_at = t_at
        elsif t_at < @early_last_timeout_at
          @needs_early_sort = true
        else
          @early_last_timeout_at = t_at
        end
        @early_timeouts[client] = t_at
      end
    end

    def delete_timeout(client)
      if @timeouts.delete(client)
        if !@earliest || @earliest.equal?(client)
          @earliest = nil
          @earliest_timeout_at = nil
          @last_timeout_at = 0.0 if @timeouts.empty?
        end
        true
      elsif @early_timeouts.delete(client)
        if !@early_earliest || @early_earliest.equal?(client)
          @early_earliest = nil
          @early_earliest_timeout_at = nil
          @early_last_timeout_at = 0.0 if @early_timeouts.empty?
        end
        true
      else
        false
      end
    end

    def sort_early_timeouts!
      sorted = @early_timeouts.sort_by { |_client, t_at| t_at }
      @early_timeouts.clear
      sorted.each { |client, t_at| @early_timeouts[client] = t_at }
      first = sorted.first
      @early_earliest = first&.first
      @early_earliest_timeout_at = first&.last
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
        if @timeouts.delete(client)
          @earliest = nil if @earliest.equal?(client)
          @last_timeout_at = 0.0 if @timeouts.empty?
        elsif @early_timeouts.delete(client)
          @early_earliest = nil if @early_earliest.equal?(client)
          @early_last_timeout_at = 0.0 if @early_timeouts.empty?
        end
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
        while (client = first_timeout) && @earliest_timeout_at < client.timeout_at
          delete_timeout(client)
          insert_timeout(client)
          break if @timeouts.empty?
        end
      end

      unless @early_timeouts.empty?
        while (client = first_early_timeout) && @early_earliest_timeout_at < client.timeout_at
          delete_timeout(client)
          insert_timeout(client)
          break if @early_timeouts.empty?
        end
        sort_early_timeouts! if @needs_early_sort
      end
    end
  end
end
