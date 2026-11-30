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
    # Maximum number of monotonic timeout lanes before falling back to
    # `@early_timeouts`. Real Puma traffic has 2-3 distinct timeout durations
    # (e.g. `first_data_timeout`, `persistent_timeout`), so 8 lanes keeps all
    # normal workloads O(1) without sorting.
    MAX_LANES = 8
    private_constant :MAX_LANES

    class TimeoutLane # :nodoc:
      attr_accessor :map, :earliest, :last_timeout_at

      def initialize
        @map = {}.compare_by_identity
        @earliest = nil
        @last_timeout_at = 0.0
      end

      def peek_earliest
        @earliest ||= (@map.each_key { |k| break k } unless @map.empty?)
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
      @lanes = [TimeoutLane.new]
      @early_timeouts = {}.compare_by_identity
      @early_earliest = nil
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
          @early_earliest ||= @early_timeouts.each_key { |k| break k } unless @early_timeouts.empty?

          if @needs_early_sort || any_moved_timeout?
            lane0 = @lanes[0]
            if !@needs_early_sort && @early_earliest.nil? && @lanes.size == 1 && lane0.map.size == 1
              earliest = lane0.peek_earliest
              lane0.map[earliest] = lane0.last_timeout_at = earliest.timeout_at
            else
              requeue_moved_timeouts
              @early_earliest ||= @early_timeouts.each_key { |k| break k } unless @early_timeouts.empty?
            end
          end

          # Wakeup any registered object that receives incoming data.
          # Block until the earliest timeout or Selector#wakeup is called.
          timeout = next_timeout

          @selector.select(timeout) do |monitor|
            monitor.interests = interests(monitor.value) unless wakeup!(monitor.value)
          end

          # Wakeup all objects that timed out.
          unless @early_timeouts.empty?
            @early_earliest ||= @early_timeouts.each_key { |k| break k }
            expire_early_timeouts if @early_earliest.timeout == 0
          end

          i = 0
          while i < @lanes.size
            lane = @lanes[i]
            earliest = lane.peek_earliest
            if earliest && earliest.timeout == 0
              expire_lane_timeouts(lane)
              i += 1 if @lanes[i].equal?(lane)
            else
              i += 1
            end
          end

          unless @input.empty?
            until @input.empty?
              client = @input.pop
              register(client) if client.io_ok?
            end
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
      @lanes.each { |lane| lane.map.each_key(&@block) }
      @selector.close
    end

    def any_moved_timeout?
      return true if @early_earliest && @early_timeouts[@early_earliest] < @early_earliest.timeout_at

      i = 0
      len = @lanes.size
      while i < len
        lane = @lanes[i]
        earliest = lane.peek_earliest
        return true if earliest && lane.map[earliest] < earliest.timeout_at
        i += 1
      end
      false
    end

    def next_timeout
      if @lanes.size == 1 && @early_earliest.nil?
        return @lanes[0].peek_earliest&.timeout
      end

      min = @early_earliest&.timeout
      i = 0
      len = @lanes.size
      while i < len
        earliest = @lanes[i].peek_earliest
        if earliest
          t = earliest.timeout
          min = t if min.nil? || t < min
        end
        i += 1
      end
      min
    end

    def expire_lane_timeouts(lane)
      timed_out = []
      lane.map.each_key do |client|
        break unless client.timeout == 0
        timed_out << client
      end
      timed_out.each { |client| wakeup!(client) }
      lane.earliest = (lane.map.each_key { |k| break k } unless lane.map.empty?)
    end

    def expire_early_timeouts
      timed_out = []
      @early_timeouts.each_key do |client|
        break unless client.timeout == 0
        timed_out << client
      end
      timed_out.each { |client| wakeup!(client) }
      @early_earliest = (@early_timeouts.each_key { |k| break k } unless @early_timeouts.empty?)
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
      t_at = client.timeout_at
      best_lane = nil
      best_last = -Float::INFINITY

      i = 0
      len = @lanes.size
      while i < len
        lane = @lanes[i]
        if lane.map.empty?
          best_lane = lane
          break
        elsif t_at >= lane.last_timeout_at && lane.last_timeout_at > best_last
          best_lane = lane
          best_last = lane.last_timeout_at
        end
        i += 1
      end

      if best_lane
        best_lane.earliest = client if best_lane.map.empty?
        best_lane.last_timeout_at = t_at
        best_lane.map[client] = t_at
      elsif len < MAX_LANES
        lane = TimeoutLane.new
        lane.earliest = client
        lane.last_timeout_at = t_at
        lane.map[client] = t_at
        @lanes << lane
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
      i = 0
      len = @lanes.size
      while i < len
        lane = @lanes[i]
        if lane.map.delete(client)
          lane.earliest = nil if lane.earliest.equal?(client)
          if lane.map.empty?
            lane.last_timeout_at = 0.0
            @lanes.delete_at(i) if len > 1
          end
          return true
        end
        i += 1
      end

      if @early_timeouts.delete(client)
        @early_earliest = nil if @early_earliest.equal?(client)
        @early_last_timeout_at = 0.0 if @early_timeouts.empty?
        return true
      end

      false
    end

    def find_queued_timeout(client)
      i = 0
      len = @lanes.size
      while i < len
        t_at = @lanes[i].map[client]
        return t_at if t_at
        i += 1
      end
      @early_timeouts[client]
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
    # Stop monitoring the object if the block returns `true`.
    def wakeup!(client)
      if @block.call client
        @selector.deregister client.to_io
        @reactor_size -= 1
        delete_timeout(client)
        true
      else
        queued_at = find_queued_timeout(client)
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

      @lanes.dup.each do |lane|
        until lane.map.empty?
          client = lane.peek_earliest
          break unless lane.map[client] < client.timeout_at
          delete_timeout(client)
          insert_timeout(client)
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
