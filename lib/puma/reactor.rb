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
    # Maximum number of monotonic timeout lanes, the primary one included,
    # before falling back to `@early_timeouts`. Mixed timeout durations
    # (e.g. `first_data_timeout`, `persistent_timeout`) each get their own lane,
    # so normal workloads stay O(1) without sorting.
    MAX_LANES = 8
    private_constant :MAX_LANES

    class TimeoutLane # :nodoc:
      attr_accessor :map, :earliest, :last_timeout_at

      def initialize(client, t_at)
        @map = {}.compare_by_identity
        @map[client] = t_at
        @earliest = client
        @last_timeout_at = t_at
      end

      def peek_earliest
        @earliest ||= @map.each_key { |k| break k }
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
      @lanes = []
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
          @early_earliest ||= @early_timeouts.each_key { |k| break k } unless @early_timeouts.empty?

          if @needs_early_sort ||
             (@earliest && @timeouts[@earliest] < @earliest.timeout_at) ||
             (@early_earliest && @early_timeouts[@early_earliest] < @early_earliest.timeout_at) ||
             (!@lanes.empty? && any_lane_moved?)
            if !@needs_early_sort && @early_earliest.nil? && @lanes.empty? && @timeouts.size == 1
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
          timeout = lanes_timeout(timeout) unless @lanes.empty?

          @selector.select(timeout) do |monitor|
            monitor.interests = interests(monitor.value) unless wakeup!(monitor.value)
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
          expire_lane_timeouts unless @lanes.empty?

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
      @timeouts.each_key(&@block)
      @lanes.each { |lane| lane.map.each_key(&@block) }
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
      if @lanes.empty? && (@timeouts.empty? || t_at >= @last_timeout_at)
        @earliest = client if @timeouts.empty?
        @last_timeout_at = t_at
        @timeouts[client] = t_at
      else
        insert_timeout(client)
      end
    rescue ArgumentError
      # unreadable clients raise error when processed by NIO
    end

    def insert_timeout(client)
      t_at = client.timeout_at
      if @lanes.empty? && (@timeouts.empty? || t_at >= @last_timeout_at)
        @earliest = client if @timeouts.empty?
        @last_timeout_at = t_at
        @timeouts[client] = t_at
      elsif !insert_into_best_lane(client, t_at)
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

    def insert_into_best_lane(client, t_at)
      if @timeouts.empty?
        @earliest = client
        @last_timeout_at = t_at
        @timeouts[client] = t_at
        return true
      end

      best = nil
      best_last = t_at >= @last_timeout_at ? @last_timeout_at : nil
      @lanes.each do |lane|
        last = lane.last_timeout_at
        if t_at >= last && (best_last.nil? || last > best_last)
          best = lane
          best_last = last
        end
      end

      if best
        best.last_timeout_at = t_at
        best.map[client] = t_at
      elsif best_last
        @last_timeout_at = t_at
        @timeouts[client] = t_at
      elsif @lanes.size < MAX_LANES - 1
        @lanes << TimeoutLane.new(client, t_at)
      else
        return false
      end
      true
    end

    def delete_timeout(client)
      if @timeouts.delete(client)
        @earliest = nil if @earliest.equal?(client)
        @last_timeout_at = 0.0 if @timeouts.empty?
      elsif !@lanes.empty? && delete_lane_timeout(client)
      elsif @early_timeouts.delete(client)
        @early_earliest = nil if @early_earliest.equal?(client)
        @early_last_timeout_at = 0.0 if @early_timeouts.empty?
      end
    end

    def delete_lane_timeout(client)
      @lanes.each_with_index do |lane, i|
        next unless lane.map.delete(client)
        lane.earliest = nil if lane.earliest.equal?(client)
        @lanes.delete_at(i) if lane.map.empty?
        return true
      end
      false
    end

    def lane_timeout_at(client)
      @lanes.each do |lane|
        t_at = lane.map[client]
        return t_at if t_at
      end
      nil
    end

    def any_lane_moved?
      @lanes.any? do |lane|
        earliest = lane.peek_earliest
        lane.map[earliest] < earliest.timeout_at
      end
    end

    def lanes_timeout(timeout)
      @lanes.each do |lane|
        t = lane.peek_earliest.timeout
        timeout = t if timeout.nil? || t < timeout
      end
      timeout
    end

    def expire_lane_timeouts
      @lanes.dup.each do |lane|
        next unless lane.peek_earliest.timeout == 0
        timed_out = []
        lane.map.each_key do |client|
          break unless client.timeout == 0
          timed_out << client
        end
        timed_out.each { |client| wakeup!(client) }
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
    # Stop monitoring the object if the block returns `true`.
    def wakeup!(client)
      if @block.call client
        @selector.deregister client.to_io
        @reactor_size -= 1
        if @timeouts.delete(client)
          @earliest = nil if @earliest.equal?(client)
          @last_timeout_at = 0.0 if @timeouts.empty?
        else
          delete_timeout(client)
        end
        true
      else
        queued_at = @timeouts[client] || (lane_timeout_at(client) unless @lanes.empty?) || @early_timeouts[client]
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
        while (client = (@earliest ||= @timeouts.each_key { |k| break k })) && @timeouts[client] < client.timeout_at
          delete_timeout(client)
          insert_timeout(client)
          break if @timeouts.empty?
        end
      end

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
