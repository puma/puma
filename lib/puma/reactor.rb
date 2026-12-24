# frozen_string_literal: true

module Puma
  class UnsupportedBackend < StandardError; end

  # Monitors a collection of IO objects, calling a block whenever
  # any monitored object either receives data or times out, or when the Reactor shuts down.
  #
  # The waiting/wake up is performed with nio4r, which will use the appropriate backend (libev,
  # Java NIO or just plain IO#select). The call to `NIO::Selector#select` will
  # 'wakeup' any IO object that receives data.
  #
  # This class additionally tracks a timeout for every added object,
  # and wakes up any object when its timeout elapses.
  #
  # The implementation uses a Queue to synchronize adding new objects from the internal select loop.
  class Reactor

    # @!attribute [rw] reactor_max
    #   Maximum number of clients in the selector.  Reset with calls to `Server.stats`.
    #   @deprecated Use `Puma.stats` / `Server#stats[:open_connections]` instead. Will be removed in Puma v9.
    attr_accessor :reactor_max

    # @deprecated Use `Puma.stats` / `Server#stats[:open_connections]` instead. Will be removed in Puma v9.
    def reactor_size
      unless defined?(@reactor_size_warned)
        @reactor_size_warned = true
        warn "Puma: `Puma::Reactor#reactor_size` is deprecated and will be removed in Puma v9. " \
             "Use `Puma.stats` / `Server#stats[:open_connections]` instead."
      end
      @reactor_size
    end

    # @api private
    def size
      @reactor_size
    end

    # Create a new Reactor to monitor IO objects added by #add.
    # The provided block will be invoked when an IO has data available to read,
    # its timeout elapses, or when the Reactor shuts down.
    def initialize(backend, &block)
      require 'nio'
      valid_backends = [:auto, *::NIO::Selector.backends]
      unless valid_backends.include?(backend)
        raise ArgumentError.new("unsupported IO selector backend: #{backend} (available backends: #{valid_backends.join(', ')})")
      end

      @selector = ::NIO::Selector.new(NIO::Selector.backends.delete(backend))
      @input = Queue.new
      @timeouts = {}.compare_by_identity
      @early_timeouts = {}.compare_by_identity
      @earliest = nil
      @early_earliest = nil
      @last_timeout_at = 0.0
      @early_last_timeout_at = 0.0
      @needs_early_sort = false
      @block = block
      @reactor_size = 0
      @reactor_max = 0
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
      @input << client
      begin
        @selector.wakeup
      rescue IOError # Ignore if selector is already closed
      end
      true
    rescue ClosedQueueError
      false
    end

    # Shutdown the reactor, blocking until the background thread is finished.
    def shutdown
      @input.close
      begin
        @selector.wakeup
      rescue IOError # Ignore if selector is already closed
      end
      @thread&.join
    end

    private

    def select_loop
      begin
        until @input.closed? && @input.empty?
          @earliest ||= @timeouts.each_key { |k| break k } unless @timeouts.empty?
          @early_earliest ||= @early_timeouts.each_key { |k| break k } unless @early_timeouts.empty?

          if @needs_early_sort ||
             (@earliest && @timeouts[@earliest] < @earliest.timeout_at) ||
             (@early_earliest && @early_timeouts[@early_earliest] < @early_earliest.timeout_at)
            if !@needs_early_sort && @early_earliest.nil? && @timeouts.size == 1
              @timeouts[@earliest] = @last_timeout_at = @earliest.timeout_at
            else
              requeue_moved_timeouts
              @earliest ||= @timeouts.each_key { |k| break k } unless @timeouts.empty?
              @early_earliest ||= @early_timeouts.each_key { |k| break k } unless @early_timeouts.empty?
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
            wakeup!(monitor.value)
          end

          # Wakeup all objects that timed out.
          unless @early_timeouts.empty?
            @early_earliest ||= @early_timeouts.each_key { |k| break k }
            expire_timeouts(@early_timeouts) if @early_earliest.timeout == 0
          end
          unless @timeouts.empty?
            @earliest ||= @timeouts.each_key { |k| break k }
            expire_timeouts(@timeouts) if @earliest.timeout == 0
          end

          unless @input.empty?
            until @input.empty?
              client = @input.pop
              register(client) if client.io_ok?
            end
            sort_early_timeouts! if @needs_early_sort
          end
        end
      rescue StandardError => e # rubocop:disable Puma/NoRescueStandardError -- Reactor thread top-level safety net to prevent silent thread death
        STDERR.puts "Error in reactor loop escaped: #{e.message} (#{e.class})"
        STDERR.puts e.backtrace

        retry
      end

      # Wakeup all remaining objects on shutdown.
      @early_timeouts.each_key(&@block)
      @timeouts.each_key(&@block)
      @selector.close
    end

    def expire_timeouts(map)
      timed_out = []
      map.each_key do |client|
        break unless client.timeout == 0
        timed_out << client
      end
      timed_out.each { |client| wakeup!(client) }
      if map.equal?(@timeouts)
        @earliest = (@timeouts.each_key { |k| break k } unless @timeouts.empty?)
      else
        @early_earliest = (@early_timeouts.each_key { |k| break k } unless @early_timeouts.empty?)
      end
    end

    # Start monitoring the object.
    def register(client)
      @selector.register(client.to_io, interests(client)).value = client
      @reactor_size += 1
      @reactor_max = @reactor_size if @reactor_max < @reactor_size
      t_at = client.timeout_at
      if @timeouts.empty? || t_at >= @last_timeout_at
        @earliest = client if @timeouts.empty?
        @last_timeout_at = t_at
        @timeouts[client] = t_at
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
      end
    rescue ArgumentError
      # unreadable clients raise error when processed by NIO
    end

    def insert_timeout(client)
      t_at = client.timeout_at
      if @timeouts.empty? || t_at >= @last_timeout_at
        @earliest = client if @timeouts.empty?
        @last_timeout_at = t_at
        @timeouts[client] = t_at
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
      end
    end

    def delete_timeout(client)
      if @timeouts.delete(client)
        @earliest = nil if @earliest.equal?(client)
        @last_timeout_at = 0.0 if @timeouts.empty?
      elsif @early_timeouts.delete(client)
        @early_earliest = nil if @early_earliest.equal?(client)
        @early_last_timeout_at = 0.0 if @early_timeouts.empty?
      end
    end

    def sort_early_timeouts!
      sorted = @early_timeouts.sort_by { |_client, t_at| t_at }
      @early_timeouts.clear
      sorted.each { |c, t_at| @early_timeouts[c] = t_at }
      @early_earliest = sorted.first&.first
      @early_last_timeout_at = sorted.last&.last || 0.0
      @needs_early_sort = false
    end

    def interests(client)
      client.write_pending? ? :w : :r
    end

    # 'Wake up' a monitored object by calling the provided block.
    # Deregister before invoking the block so the reactor never touches
    # `client.to_io` after ownership is transferred to the thread pool.
    # Re-register the object if the block returns `false` or raises.
    def wakeup!(client)
      @selector.deregister client.to_io
      @reactor_size -= 1
      delete_timeout(client)

      if @block.call client
        true
      else
        register(client) if client.io_ok?
        sort_early_timeouts! if @needs_early_sort
        false
      end
    rescue StandardError # rubocop:disable Puma/NoRescueStandardError -- Re-register client before bubbling wake block error to select_loop
      register(client) if client.io_ok?
      sort_early_timeouts! if @needs_early_sort
      raise
    end

    # Timeouts are ordered by the timeout each client had when it was queued.
    # Timeouts that moved earlier are requeued in `wakeup!`. Timeouts that moved
    # later are requeued here, once the client reaches the front of its lane.
    def requeue_moved_timeouts
      sort_early_timeouts! if @needs_early_sort

      unless @timeouts.empty?
        while (client = (@earliest ||= @timeouts.each_key { |k| break k })) && @timeouts[client] < client.timeout_at
          delete_timeout(client)
          insert_timeout(client)
          break if @timeouts.empty?
        end
      end

      unless @early_timeouts.empty?
        while (client = (@early_earliest ||= @early_timeouts.each_key { |k| break k })) && @early_timeouts[client] < client.timeout_at
          delete_timeout(client)
          insert_timeout(client)
          break if @early_timeouts.empty?
        end
        sort_early_timeouts! if @needs_early_sort
      end
    end
  end
end
