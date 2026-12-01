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
    # Maximum number of timeout lanes besides `@timeouts`. Each lane is kept
    # in deadline order so mixed timeout durations (e.g. `first_data_timeout`
    # and `persistent_timeout`) stay O(1). Once all are in use, the last lane
    # takes every client that fits nowhere else and is sorted on demand.
    MAX_LANES = 7
    private_constant :MAX_LANES

    class TimeoutLane # :nodoc:
      attr_reader :map, :last_timeout_at

      def initialize
        @map = {}.compare_by_identity
        @earliest = nil
        @last_timeout_at = 0.0
        @unsorted = false
      end

      def add(client, t_at)
        @earliest = client if @map.empty?
        if t_at < @last_timeout_at
          @unsorted = true
        else
          @last_timeout_at = t_at
        end
        @map[client] = t_at
      end

      def delete(client)
        return false unless @map.delete(client)
        @earliest = nil if @earliest.equal?(client)
        true
      end

      def earliest
        if @unsorted
          sorted = @map.sort_by { |_client, t_at| t_at }
          @map.clear
          sorted.each { |c, t_at| @map[c] = t_at }
          @earliest = nil
          @unsorted = false
        end
        @earliest ||= @map.each_key { |k| break k }
      end

      def moved?
        client = earliest
        @map[client] < client.timeout_at
      end
    end
    private_constant :TimeoutLane

    # @!attribute [rw] reactor_max
    #   Maximum number of clients in the selector.  Reset with calls to `Server.stats`.
    attr_accessor :reactor_max
    attr_reader :reactor_size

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
      @lanes = nil
      @earliest = nil
      @last_timeout_at = 0.0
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
      @selector.wakeup
      true
    rescue ClosedQueueError, IOError # Ignore if selector is already closed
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

          if (@earliest && @timeouts[@earliest] < @earliest.timeout_at) ||
             @lanes&.any?(&:moved?)
            if !@lanes && @timeouts.size == 1
              @timeouts[@earliest] = @last_timeout_at = @earliest.timeout_at
            else
              requeue_moved_timeouts
              @earliest ||= @timeouts.each_key { |k| break k } unless @timeouts.empty?
            end
          end

          # Wakeup any registered object that receives incoming data.
          # Block until the earliest timeout or Selector#wakeup is called.
          timeout = if @lanes
            lanes_timeout
          else
            @earliest&.timeout
          end

          @selector.select(timeout) do |monitor|
            monitor.interests = interests(monitor.value) unless wakeup!(monitor.value)
          end

          # Wakeup all objects that timed out.
          unless @timeouts.empty?
            @earliest ||= @timeouts.each_key { |k| break k }
            expire_timeouts(@timeouts) if @earliest.timeout == 0
          end
          @lanes&.dup&.each { |lane| expire_timeouts(lane.map) if lane.earliest.timeout == 0 }

          unless @input.empty?
            until @input.empty?
              client = @input.pop
              register(client) if client.io_ok?
            end
          end
        end
      rescue StandardError => e
        STDERR.puts "Error in reactor loop escaped: #{e.message} (#{e.class})"
        STDERR.puts e.backtrace

        retry
      end

      # Wakeup all remaining objects on shutdown.
      @timeouts.each_key(&@block)
      @lanes&.each { |lane| lane.map.each_key(&@block) }
      @selector.close
    end

    def expire_timeouts(map)
      timed_out = []
      map.each_key do |client|
        break unless client.timeout == 0
        timed_out << client
      end
      timed_out.each { |client| wakeup!(client) }
    end

    def lanes_timeout
      timeout = @earliest&.timeout
      @lanes.each do |lane|
        t = lane.earliest.timeout
        timeout = t if timeout.nil? || t < timeout
      end
      timeout
    end

    # Start monitoring the object.
    def register(client)
      @selector.register(client.to_io, interests(client)).value = client
      @reactor_size += 1
      @reactor_max = @reactor_size if @reactor_max < @reactor_size
      t_at = client.timeout_at
      if @timeouts.empty? || (t_at >= @last_timeout_at && !@lanes)
        @earliest = client if @timeouts.empty?
        @last_timeout_at = t_at
        @timeouts[client] = t_at
      else
        insert_lane_timeout(client, t_at)
      end
    rescue ArgumentError
      # unreadable clients raise error when processed by NIO
    end

    def insert_timeout(client)
      t_at = client.timeout_at
      if @timeouts.empty? || (t_at >= @last_timeout_at && !@lanes)
        @earliest = client if @timeouts.empty?
        @last_timeout_at = t_at
        @timeouts[client] = t_at
      else
        insert_lane_timeout(client, t_at)
      end
    end

    # Best fit: the lane whose latest deadline is closest below this one, so
    # each stream of same-length timeouts keeps to its own lane.
    def insert_lane_timeout(client, t_at)
      best = nil
      best_last = @last_timeout_at if t_at >= @last_timeout_at
      @lanes&.each do |lane|
        last = lane.last_timeout_at
        if t_at >= last && (best_last.nil? || last > best_last)
          best = lane
          best_last = last
        end
      end

      if best
        best.add(client, t_at)
      elsif best_last
        @last_timeout_at = t_at
        @timeouts[client] = t_at
      elsif (@lanes ||= []).size < MAX_LANES
        (@lanes << TimeoutLane.new).last.add(client, t_at)
      else
        @lanes.last.add(client, t_at)
      end
    end

    def delete_timeout(client)
      if @timeouts.delete(client)
        @earliest = nil if @earliest.equal?(client)
        @last_timeout_at = 0.0 if @timeouts.empty?
      elsif @lanes
        delete_lane_timeout(client)
      end
    end

    def delete_lane_timeout(client)
      @lanes.each_with_index do |lane, i|
        next unless lane.delete(client)
        if lane.map.empty?
          @lanes.delete_at(i)
          @lanes = nil if @lanes.empty?
        end
        return
      end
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
        elsif @lanes
          delete_lane_timeout(client)
        end
        true
      else
        queued_at = @timeouts[client] || @lanes&.each { |lane| t_at = lane.map[client] and break t_at }
        if queued_at.is_a?(Float) && client.timeout_at < queued_at
          delete_timeout(client)
          insert_timeout(client)
        end
        false
      end
    end

    # Timeouts are ordered by the timeout each client had when it was queued.
    # Timeouts that moved earlier are requeued in `wakeup!`. Timeouts that moved
    # later are requeued here, once the client reaches the front of its lane.
    def requeue_moved_timeouts
      unless @timeouts.empty?
        while (client = (@earliest ||= @timeouts.each_key { |k| break k })) && @timeouts[client] < client.timeout_at
          delete_timeout(client)
          insert_timeout(client)
          break if @timeouts.empty?
        end
      end

      @lanes&.dup&.each do |lane|
        until lane.map.empty? || !lane.moved?
          client = lane.earliest
          delete_timeout(client)
          insert_timeout(client)
        end
      end
    end
  end
end
