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
    NEG_INF = -Float::INFINITY
    private_constant :NEG_INF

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

      # Monotonic deadlines go into `@earliest` (head slot) and `@timeouts`
      # (remaining clients in insertion order) for O(1) insert/delete/peek
      # with zero hash operations when 0 or 1 client is waiting.
      # Out-of-order earlier deadlines go into an indexed binary min-heap
      # (`@early_heap`, `@early_times`, `@early_seqs`, `@early_pos`) with
      # zero-allocation O(log N) insert/delete/pop and FIFO tie-breaking.
      @timeouts = {}.compare_by_identity
      @earliest = nil
      @earliest_timeout_at = nil
      @last_timeout_at = NEG_INF

      @early_heap = []
      @early_times = []
      @early_seqs = []
      @early_pos = {}.compare_by_identity
      @early_seq = 0

      @block = block
      @reactor_size = 0
      @reactor_max = 0
      @on_batch_done = on_batch_done
      @native_selector = native_selector
      @shutdown = false

      if native_selector
        @mutex = Mutex.new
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
      return add_native(client) if @native_selector && @selector.equal?(@native_selector)

      @input << client
      @selector.wakeup
      true
    rescue ClosedQueueError, IOError # Ignore if selector is already closed
      false
    end

    # Shutdown the reactor, blocking until the background thread is finished.
    def shutdown
      if @native_selector && @selector.equal?(@native_selector)
        @mutex.synchronize do
          return if @shutdown
          @shutdown = true
        end
        @native_selector.wakeup
        @thread&.join
        return
      end

      @input.close
      @shutdown = true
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
      return select_loop_native if @native_selector && @selector.equal?(@native_selector)

      input = @input
      selector = @selector
      timeouts = @timeouts
      early_heap = @early_heap
      early_times = @early_times
      early_pos = @early_pos
      block = @block
      on_batch_done = @on_batch_done
      expired_buf = []

      earliest = @earliest
      earliest_at = @earliest_timeout_at
      last_timeout_at = @last_timeout_at
      @earliest = nil
      @earliest_timeout_at = nil
      timeouts_size = timeouts.size
      early_size = early_heap.size
      now = nil

      begin
        until @shutdown && input.empty?
          # Block until the earliest timeout or Selector#wakeup is called.
          if early_size == 0
            if earliest
              now ||= Process.clock_gettime(Process::CLOCK_MONOTONIC)
              rem = earliest_at - now
              timeout = rem > 0 ? rem : 0.0
            else
              timeout = nil
            end
          else
            early_at = early_times[0]
            next_at = earliest && earliest_at < early_at ? earliest_at : early_at
            now ||= Process.clock_gettime(Process::CLOCK_MONOTONIC)
            rem = next_at - now
            timeout = rem > 0 ? rem : 0.0
          end

          # Wakeup any registered object that receives incoming data.
          selector.select(timeout) do |monitor|
            client = monitor.value
            if block.call(client)
              selector.deregister(client.to_io)
              @reactor_size -= 1
              if earliest.equal?(client)
                if timeouts_size == 0
                  earliest = nil
                  earliest_at = nil
                  last_timeout_at = NEG_INF
                else
                  k = v = nil
                  timeouts.each do |c, t|
                    k = c
                    v = t
                    break
                  end
                  timeouts.delete(k)
                  timeouts_size -= 1
                  earliest = k
                  earliest_at = v
                end
              elsif timeouts_size > 0 && timeouts.delete(client)
                timeouts_size -= 1
              elsif early_size > 0 && (idx = early_pos.delete(client))
                early_remove_at(idx)
                early_size -= 1
              end
            else
              @earliest = earliest
              @earliest_timeout_at = earliest_at
              @last_timeout_at = last_timeout_at
              begin
                handle_unwoken_client(monitor, client)
              ensure
                earliest = @earliest
                earliest_at = @earliest_timeout_at
                last_timeout_at = @last_timeout_at
                @earliest = nil
                @earliest_timeout_at = nil
                timeouts_size = timeouts.size
                early_size = early_heap.size
              end
            end
          end

          # Wakeup all objects that timed out.
          if earliest || early_size > 0
            now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            if (early_size > 0 && early_times[0] <= now) || (earliest && earliest_at <= now)
              @earliest = earliest
              @earliest_timeout_at = earliest_at
              @last_timeout_at = last_timeout_at
              begin
                expire_timeouts(now, expired_buf)
              ensure
                earliest = @earliest
                earliest_at = @earliest_timeout_at
                last_timeout_at = @last_timeout_at
                @earliest = nil
                @earliest_timeout_at = nil
                timeouts_size = timeouts.size
                early_size = early_heap.size
              end
              now = nil
            end
          else
            now = nil
          end

          on_batch_done&.call

          unless input.empty?
            begin
              client = input.pop
              if client.io_ok?
                begin
                  selector.register(client.to_io, client.write_pending? ? :w : :r).value = client
                  @reactor_size += 1
                  @reactor_max = @reactor_size if @reactor_max < @reactor_size
                  t_at = client.timeout_at
                  if earliest.nil?
                    earliest = client
                    earliest_at = t_at
                    last_timeout_at = t_at
                  elsif t_at >= last_timeout_at
                    last_timeout_at = t_at
                    timeouts[client] = t_at
                    timeouts_size += 1
                  else
                    early_insert(client, t_at)
                    early_size += 1
                  end
                rescue ArgumentError
                  # unreadable clients raise error when processed by NIO
                end
              end
            end until input.empty?
          end
        end
      rescue StandardError => e
        STDERR.puts "Error in reactor loop escaped: #{e.message} (#{e.class})"
        STDERR.puts e.backtrace
        now = nil

        retry
      end

      # Wakeup all remaining objects on shutdown.
      early_heap.each(&block)
      block.call(earliest) if earliest
      timeouts.each_key(&block)
      on_batch_done&.call
      selector.close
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

            collect_expired_early_locked(now, timed_out) unless @early_heap.empty?
            collect_expired_main_locked(now, timed_out) if @earliest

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
        remaining = @early_heap.dup
        remaining << @earliest if @earliest
        remaining.concat(@timeouts.keys)
        @early_heap.clear
        @early_times.clear
        @early_seqs.clear
        @early_pos.clear
        @timeouts.clear
        @earliest = nil
        @earliest_timeout_at = nil
        @last_timeout_at = NEG_INF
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
      if @earliest && @earliest_timeout_at < @earliest.timeout_at
        if @timeouts.empty?
          @last_timeout_at = @earliest_timeout_at = @earliest.timeout_at
        else
          requeue_moved_main_timeouts
        end
      end

      if !@early_heap.empty? && @early_times[0] < @early_heap[0].timeout_at
        requeue_moved_early_timeouts
      end

      if @early_heap.empty?
        @earliest ? @earliest_timeout_at : nil
      else
        early_at = @early_times[0]
        @earliest && @earliest_timeout_at < early_at ? @earliest_timeout_at : early_at
      end
    end

    def collect_expired_early_locked(now, timed_out)
      heap = @early_heap
      times = @early_times
      pos = @early_pos
      while !heap.empty? && times[0] <= now
        client = heap[0]
        t_at = client.timeout_at
        if t_at > now
          requeue_early_root(client, t_at)
        else
          pos.delete(client)
          early_remove_at(0)
          timed_out << client
        end
      end
    end

    def collect_expired_main_locked(now, timed_out)
      while @earliest && @earliest_timeout_at <= now
        client = @earliest
        t_at = client.timeout_at
        if @timeouts.empty?
          @earliest = nil
          @earliest_timeout_at = nil
          @last_timeout_at = NEG_INF
        else
          promote_next_earliest
        end

        if t_at > now
          insert_timeout_at(client, t_at)
        else
          timed_out << client
        end
      end
    end

    def promote_next_earliest
      k = v = nil
      @timeouts.each do |client, t_at|
        k = client
        v = t_at
        break
      end
      @timeouts.delete(k)
      @earliest = k
      @earliest_timeout_at = v
    end

    def expire_timeouts(now, expired_buf)
      expired_buf.clear
      collect_expired_early_locked(now, expired_buf) unless @early_heap.empty?
      collect_expired_main_locked(now, expired_buf) if @earliest
      wake_expired_clients(expired_buf) unless expired_buf.empty?
    end

    def wake_expired_clients(expired_buf)
      selector = @selector
      block = @block
      i = 0
      len = expired_buf.size
      begin
        while i < len
          client = expired_buf[i]
          if block.call(client)
            selector.deregister(client.to_io)
            @reactor_size -= 1
          else
            insert_timeout_at(client, client.timeout_at)
          end
          i += 1
        end
      rescue StandardError
        while i < len
          c = expired_buf[i]
          insert_timeout_at(c, c.timeout_at)
          i += 1
        end
        raise
      end
    end

    def handle_unwoken_client(monitor, client)
      t_at = client.timeout_at
      if @earliest.equal?(client)
        if t_at < @earliest_timeout_at
          @earliest_timeout_at = t_at
          @last_timeout_at = t_at if @timeouts.empty?
        elsif t_at > @earliest_timeout_at
          if @timeouts.empty?
            @earliest_timeout_at = t_at
            @last_timeout_at = t_at
          else
            promote_next_earliest
            insert_timeout_at(client, t_at)
          end
        end
      elsif (queued_at = @timeouts[client])
        if t_at != queued_at
          @timeouts.delete(client)
          insert_timeout_at(client, t_at)
        end
      elsif (idx = @early_pos[client])
        old_t = @early_times[idx]
        if t_at < old_t
          early_decrease_key(idx, client, t_at)
        elsif t_at > old_t
          if @earliest.nil? || t_at >= @last_timeout_at
            @early_pos.delete(client)
            early_remove_at(idx)
            insert_timeout_at(client, t_at)
          else
            early_sift_down(idx, client, t_at, @early_seq += 1)
          end
        end
      end
      monitor.interests = client.write_pending? ? :w : :r
    end

    def insert_timeout(client)
      insert_timeout_at(client, client.timeout_at)
    end

    def insert_timeout_at(client, t_at)
      if @earliest.nil?
        @earliest = client
        @earliest_timeout_at = t_at
        @last_timeout_at = t_at
      elsif t_at >= @last_timeout_at
        @last_timeout_at = t_at
        @timeouts[client] = t_at
      else
        early_insert(client, t_at)
      end
    end

    def delete_timeout(client)
      if @earliest.equal?(client)
        if @timeouts.empty?
          @earliest = nil
          @earliest_timeout_at = nil
          @last_timeout_at = NEG_INF
        else
          promote_next_earliest
        end
        true
      elsif @timeouts.delete(client)
        true
      elsif (idx = @early_pos.delete(client))
        early_remove_at(idx)
        true
      else
        false
      end
    end

    def early_insert(client, t_at)
      heap = @early_heap
      times = @early_times
      seqs = @early_seqs
      pos = @early_pos
      seq = (@early_seq += 1)
      idx = heap.size

      while idx > 0
        parent = (idx - 1) >> 1
        pt = times[parent]
        break unless t_at < pt

        pc = heap[parent]
        heap[idx] = pc
        times[idx] = pt
        seqs[idx] = seqs[parent]
        pos[pc] = idx
        idx = parent
      end

      heap[idx] = client
      times[idx] = t_at
      seqs[idx] = seq
      pos[client] = idx
    end

    def early_decrease_key(idx, client, t_at)
      heap = @early_heap
      times = @early_times
      seqs = @early_seqs
      pos = @early_pos
      seq = (@early_seq += 1)

      while idx > 0
        parent = (idx - 1) >> 1
        pt = times[parent]
        break unless t_at < pt

        pc = heap[parent]
        heap[idx] = pc
        times[idx] = pt
        seqs[idx] = seqs[parent]
        pos[pc] = idx
        idx = parent
      end

      heap[idx] = client
      times[idx] = t_at
      seqs[idx] = seq
      pos[client] = idx
    end

    def early_remove_at(idx)
      heap = @early_heap
      times = @early_times
      seqs = @early_seqs
      last_c = heap.pop
      last_t = times.pop
      last_s = seqs.pop
      size = heap.size
      return if idx == size

      pos = @early_pos
      if idx > 0
        parent = (idx - 1) >> 1
        pt = times[parent]
        if last_t < pt || (last_t == pt && last_s < seqs[parent])
          loop do
            pc = heap[parent]
            heap[idx] = pc
            times[idx] = pt
            seqs[idx] = seqs[parent]
            pos[pc] = idx
            idx = parent
            break if idx == 0

            parent = (idx - 1) >> 1
            pt = times[parent]
            break unless last_t < pt || (last_t == pt && last_s < seqs[parent])
          end
          heap[idx] = last_c
          times[idx] = last_t
          seqs[idx] = last_s
          pos[last_c] = idx
          return
        end
      end

      early_sift_down(idx, last_c, last_t, last_s)
    end

    def early_sift_down(idx, client, t_at, seq)
      heap = @early_heap
      times = @early_times
      seqs = @early_seqs
      pos = @early_pos
      size = heap.size
      half = size >> 1

      while idx < half
        left = (idx << 1) + 1
        right = left + 1
        child = left
        ct = times[left]
        cs = seqs[left]
        if right < size
          rt = times[right]
          if rt < ct || (rt == ct && seqs[right] < cs)
            child = right
            ct = rt
            cs = seqs[right]
          end
        end
        break unless ct < t_at || (ct == t_at && cs < seq)

        cc = heap[child]
        heap[idx] = cc
        times[idx] = ct
        seqs[idx] = cs
        pos[cc] = idx
        idx = child
      end

      heap[idx] = client
      times[idx] = t_at
      seqs[idx] = seq
      pos[client] = idx
    end

    def requeue_early_root(client, t_at)
      if @earliest.nil? || t_at >= @last_timeout_at
        @early_pos.delete(client)
        early_remove_at(0)
        insert_timeout_at(client, t_at)
      else
        early_sift_down(0, client, t_at, @early_seq += 1)
      end
    end

    def requeue_moved_main_timeouts
      while @earliest
        client = @earliest
        t_at = client.timeout_at
        break unless @earliest_timeout_at < t_at

        if @timeouts.empty?
          @earliest_timeout_at = t_at
          @last_timeout_at = t_at
          break
        end
        promote_next_earliest
        insert_timeout_at(client, t_at)
      end
    end

    def requeue_moved_early_timeouts
      heap = @early_heap
      times = @early_times
      until heap.empty?
        client = heap[0]
        t_at = client.timeout_at
        break unless times[0] < t_at

        requeue_early_root(client, t_at)
      end
    end
  end
end
