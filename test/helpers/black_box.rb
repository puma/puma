# frozen_string_literal: true

require "json"
require "socket"
require "tmpdir"
require "fileutils"
require "timeout"
require_relative "tmp_path"

# Black-box end-to-end test harness for Puma.
#
# Drives a real `bin/puma` subprocess strictly through its external interfaces:
# CLI arguments, `config/puma.rb` DSL, Rack apps, TCP/Unix/TLS sockets, signals,
# stdout/stderr, and the control server HTTP API.
#
# No Puma internal classes (`Puma::Server`, `Puma::Client`, `Puma::Reactor`,
# `Puma::ThreadPool`, `Puma::HttpParser`, `Puma::MiniSSL`) are instantiated or
# inspected in the test process.
module BlackBox
  HOST = "127.0.0.1"
  CRLF = "\r\n"
  HEADER_TERMINATOR = "\r\n\r\n"
  NO_ENTITY_BODY_STATUSES = [204, 304].freeze
  READ_CHUNK_SIZE = 65_536

  # Value object representing one HTTP/1.x response parsed from raw wire bytes.
  class WireResponse
    attr_reader :status_line, :status, :headers, :body, :raw

    def initialize(status_line:, status:, headers:, body:, raw:)
      @status_line = status_line
      @status = status
      @headers = headers
      @body = body
      @raw = raw
    end

    def header_lines
      @headers.map { |name, value| "#{name}: #{value}" }
    end

    def header_values(name)
      downcased = name.downcase
      @headers.filter_map { |key, value| value if key.downcase == downcased }
    end

    def header(name)
      header_values(name).first
    end

    def headers_hash
      result = {}
      @headers.each do |name, value|
        key = name.downcase
        result[key] = result.key?(key) ? "#{result[key]}, #{value}" : value
      end
      result
    end

    def chunked?
      header_values("transfer-encoding").any? { |value| value.downcase.include?("chunked") }
    end

    def decoded_body
      return @body unless chunked?

      decode_chunked_body(@body)
    end

    def lowercase_header_names?
      @headers.all? { |name, _| !/[A-Z]/.match?(name) }
    end

    private

    def decode_chunked_body(encoded)
      decoded = +"".b
      pos = 0
      loop do
        line_end = encoded.index(CRLF, pos)
        raise "Malformed chunked body: missing chunk size CRLF at offset #{pos}" unless line_end

        size_token = encoded.byteslice(pos, line_end - pos).split(";", 2).first.strip
        chunk_size = Integer(size_token, 16)
        pos = line_end + 2
        break if chunk_size.zero?

        decoded << encoded.byteslice(pos, chunk_size)
        pos += chunk_size + 2
      end
      decoded
    end
  end

  # Buffered non-blocking HTTP/1.x wire socket wrapper.
  #
  # Keeps unread trailing bytes in an internal buffer so pipelined responses
  # and 1xx interim responses followed by final responses are parsed accurately
  # without losing bytes across TCP reads.
  class WireSocket
    def initialize(io)
      @io = io
      @buffer = +"".b
    end

    def to_io
      @io.to_io
    end

    def closed?
      @io.closed?
    end

    def close
      return if @io.closed?

      if @io.respond_to?(:sysclose)
        @io.sync_close = true
        @io.sysclose
      else
        @io.close
      end
    rescue IOError, SystemCallError
      nil
    end

    def close_write
      @io.close_write
    end

    def setsockopt(*args)
      @io.to_io.setsockopt(*args)
    end

    def cipher
      @io.cipher
    end

    def compression
      @io.respond_to?(:compression) ? @io.compression : nil
    end

    def write(bytes)
      data = bytes.b
      written = 0
      while written < data.bytesize
        result = @io.write_nonblock(data.byteslice(written..-1), exception: false)
        case result
        when Integer
          written += result
        when :wait_writable
          raise Timeout::Error, "Timed out waiting to write to socket" unless @io.to_io.wait_writable(10)
        when :wait_readable
          raise Timeout::Error, "Timed out waiting for TLS read during write" unless @io.to_io.wait_readable(10)
        end
      end
      written
    end

    def read_some(max_bytes = READ_CHUNK_SIZE, timeout: 10)
      unless @buffer.empty?
        return @buffer.slice!(0, max_bytes)
      end

      deadline = monotonic_now + timeout
      chunk = read_chunk_from_io(max_bytes, deadline)
      raise EOFError, "Peer closed socket" if chunk.nil?

      chunk
    end

    def read_until(marker, timeout: 10)
      deadline = monotonic_now + timeout
      target = marker.b

      loop do
        idx = @buffer.index(target)
        return @buffer.slice!(0, idx + target.bytesize) if idx

        chunk = read_chunk_from_io(READ_CHUNK_SIZE, deadline)
        raise EOFError, "Peer closed socket before #{marker.inspect}; buffered=#{@buffer.inspect}" if chunk.nil?

        @buffer << chunk
      end
    end

    def read_until_eof(timeout: 10)
      deadline = monotonic_now + timeout
      output = @buffer.slice!(0..-1)

      loop do
        chunk = read_chunk_from_io(READ_CHUNK_SIZE, deadline)
        break if chunk.nil?

        output << chunk
      end
      output
    rescue Errno::ECONNRESET, Errno::ECONNABORTED, EOFError
      output
    end

    def read_response(timeout: 10, head_request: false)
      deadline = monotonic_now + timeout
      head_bytes = read_head_bytes(deadline)
      status_line, status, headers = parse_head(head_bytes)

      body_bytes =
        if response_without_body?(status, head_request)
          +"".b
        elsif chunked_headers?(headers)
          read_chunked_body_bytes(deadline)
        elsif (content_length = content_length_from(headers))
          read_exact_bytes(content_length, deadline)
        else
          read_until_eof_with_deadline(deadline)
        end

      WireResponse.new(
        status_line: status_line,
        status: status,
        headers: headers,
        body: body_bytes,
        raw: head_bytes + body_bytes
      )
    end

    def closed_by_peer?(timeout: 5)
      deadline = monotonic_now + timeout
      loop do
        remaining = deadline - monotonic_now
        return false if remaining <= 0

        next unless @io.to_io.wait_readable([remaining, 0.05].min)

        result = @io.read_nonblock(1024, exception: false)
        return true if result.nil?
        return false if result.is_a?(String) && !result.empty?
      end
    rescue EOFError, IOError, SystemCallError
      true
    end

    private

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def read_chunk_from_io(max_bytes, deadline)
      loop do
        result = @io.read_nonblock(max_bytes, exception: false)
        case result
        when String
          return result
        when nil
          return nil
        when :wait_readable
          remaining = deadline - monotonic_now
          raise Timeout::Error, "Timed out waiting for socket to become readable" if remaining <= 0

          @io.to_io.wait_readable([remaining, 0.25].min)
        when :wait_writable
          remaining = deadline - monotonic_now
          raise Timeout::Error, "Timed out waiting for socket to become writable" if remaining <= 0

          @io.to_io.wait_writable([remaining, 0.25].min)
        end
      end
    end

    def read_head_bytes(deadline)
      loop do
        idx = @buffer.index(HEADER_TERMINATOR)
        return @buffer.slice!(0, idx + HEADER_TERMINATOR.bytesize) if idx

        chunk = read_chunk_from_io(READ_CHUNK_SIZE, deadline)
        if chunk.nil?
          raise EOFError, "Peer closed socket before completing HTTP headers (buffered=#{@buffer.inspect})"
        end

        @buffer << chunk
      end
    end

    def parse_head(head_bytes)
      lines = head_bytes.byteslice(0, head_bytes.bytesize - HEADER_TERMINATOR.bytesize).split(CRLF)
      status_line = lines.shift.to_s
      match = /\AHTTP\/1\.[01] (\d{3})/.match(status_line)
      raise "Malformed HTTP status line: #{status_line.inspect}" unless match

      status = match[1].to_i
      headers = lines.map do |line|
        name, value = line.split(":", 2)
        [name, value.to_s.lstrip]
      end
      [status_line, status, headers]
    end

    def response_without_body?(status, head_request)
      head_request || (status >= 100 && status < 200) || NO_ENTITY_BODY_STATUSES.include?(status)
    end

    def chunked_headers?(headers)
      headers.any? { |name, value| name.downcase == "transfer-encoding" && value.downcase.include?("chunked") }
    end

    def content_length_from(headers)
      pair = headers.find { |name, _| name.downcase == "content-length" }
      return nil unless pair && /\A\d+\z/.match?(pair[1].strip)

      pair[1].strip.to_i
    end

    def read_exact_bytes(length, deadline)
      while @buffer.bytesize < length
        chunk = read_chunk_from_io(READ_CHUNK_SIZE, deadline)
        break if chunk.nil?

        @buffer << chunk
      end
      @buffer.slice!(0, [length, @buffer.bytesize].min)
    end

    def read_chunked_body_bytes(deadline)
      raw_chunks = +"".b
      loop do
        size_line = read_line_with_deadline(deadline)
        raw_chunks << size_line
        size_token = size_line.byteslice(0, size_line.bytesize - 2).split(";", 2).first.strip
        chunk_size = Integer(size_token, 16)

        if chunk_size.zero?
          loop do
            trailer_line = read_line_with_deadline(deadline)
            raw_chunks << trailer_line
            break if trailer_line == CRLF
          end
          break
        end

        raw_chunks << read_exact_bytes(chunk_size + 2, deadline)
      end
      raw_chunks
    end

    def read_line_with_deadline(deadline)
      loop do
        idx = @buffer.index(CRLF)
        return @buffer.slice!(0, idx + 2) if idx

        chunk = read_chunk_from_io(READ_CHUNK_SIZE, deadline)
        raise EOFError, "Peer closed socket mid-chunked response (buffered=#{@buffer.inspect})" if chunk.nil?

        @buffer << chunk
      end
    end

    def read_until_eof_with_deadline(deadline)
      output = @buffer.slice!(0..-1)
      loop do
        chunk = read_chunk_from_io(READ_CHUNK_SIZE, deadline)
        break if chunk.nil?

        output << chunk
      end
      output
    rescue Errno::ECONNRESET, Errno::ECONNABORTED, EOFError
      output
    end
  end

  # Thread-safe line buffer drained continuously by a reader thread so child
  # stdout/stderr pipes never fill up and block the server.
  class StreamCollector
    def initialize(io)
      @io = io
      @mutex = Mutex.new
      @cond = ConditionVariable.new
      @lines = []
      @closed = false
      @thread = Thread.new { drain_loop }
    end

    def text
      @mutex.synchronize { @lines.join }
    end

    def lines
      @mutex.synchronize { @lines.dup }
    end

    def wait_for(pattern, timeout: 10, start_index: 0)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      @mutex.synchronize do
        idx = start_index
        loop do
          while idx < @lines.size
            line = @lines[idx]
            idx += 1
            return [line, idx] if match_pattern?(line, pattern)
          end

          return nil if @closed

          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return nil if remaining <= 0

          @cond.wait(@mutex, remaining)
        end
      end
    end

    def join(timeout: 5)
      @thread.join(timeout)
      @io.close unless @io.closed?
    rescue IOError
      nil
    end

    private

    def match_pattern?(line, pattern)
      pattern.is_a?(Regexp) ? pattern.match?(line) : line.include?(pattern)
    end

    def drain_loop
      while (line = @io.gets)
        @mutex.synchronize do
          @lines << line.sub(/\r\n\z/, "\n")
          @cond.broadcast
        end
      end
    rescue IOError
      nil
    ensure
      @mutex.synchronize do
        @closed = true
        @cond.broadcast
      end
    end
  end

  # Manages a real `bin/puma` subprocess with explicit lifecycle and accessors.
  class Server
    LIB_DIR = File.expand_path("../../lib", __dir__)
    PUMA_BIN = File.expand_path("../../bin/puma", __dir__)
    DEFAULT_CONTROL_TOKEN = "blackbox-token"

    attr_reader :pid, :port, :ports, :ssl_port, :ssl_ports, :unix_path,
      :control_port, :control_path, :control_token, :worker_pids, :tmpdir

    def self.start(config: nil, rackup: nil, rackup_source: nil, workers: 0, threads: "1:4", **options)
      server = new(
        config: config,
        rackup: rackup,
        rackup_source: rackup_source,
        workers: workers,
        threads: threads,
        **options
      )
      server.boot
      server
    end

    def initialize(config: nil, rackup: nil, rackup_source: nil, workers: 0, threads: "1:4", **options)
      @config_source = config
      @rackup_path = rackup
      @rackup_source = rackup_source
      @workers = workers
      @threads = threads
      @bind = options.key?(:bind) ? options[:bind] : :tcp
      @control = options.fetch(:control, Puma::IS_WINDOWS)
      @control_token = options.fetch(:control_token, DEFAULT_CONTROL_TOKEN)
      @environment = options.fetch(:environment, "development")
      @extra_env = options.fetch(:env, {})
      @extra_argv = Array(options.fetch(:argv, []))
      @chdir = options[:chdir]
      @unbundled_env = options.fetch(:unbundled_env, false)
      @boot_timeout = options.fetch(:boot_timeout, Puma::IS_JRUBY ? 25 : 15)
      @wait_for_boot = options.fetch(:wait_for_boot, true)

      @tmpdir = Dir.mktmpdir("puma_bb_", TmpPath::PUMA_TMPDIR)
      @sockets = []
      @ports = []
      @ssl_ports = []
      @worker_pids = []
      @stopped = false
      @exit_status = nil
    end

    def boot
      cmd = build_command
      env = build_env

      out_r, out_w = IO.pipe
      err_r, err_w = IO.pipe

      spawn_opts = { out: out_w, err: err_w }
      spawn_opts[:pgroup] = true unless Puma::IS_WINDOWS
      spawn_opts[:chdir] = @chdir if @chdir

      if @unbundled_env
        clean_env = Bundler.unbundled_env.merge(env)
        spawn_opts[:unsetenv_others] = true
        @pid = Process.spawn(clean_env, *cmd, **spawn_opts)
      else
        @pid = Process.spawn(env, *cmd, **spawn_opts)
      end
      @pgid = Puma::IS_WINDOWS ? nil : @pid
      out_w.close
      err_w.close

      @stdout_collector = StreamCollector.new(out_r)
      @stderr_collector = StreamCollector.new(err_r)

      wait_until_booted if @wait_for_boot
      self
    rescue StandardError
      stop(signal: :KILL, force: true)
      raise
    end

    def stdout
      @stdout_collector ? @stdout_collector.text : ""
    end

    def stderr
      @stderr_collector ? @stderr_collector.text : ""
    end

    def wait_for_stdout(pattern, timeout: 10)
      found = @stdout_collector.wait_for(pattern, timeout: timeout)
      return found.first if found

      raise Timeout::Error, failure_context("Timed out waiting for stdout matching #{pattern.inspect}")
    end

    def wait_for_stderr(pattern, timeout: 10)
      found = @stderr_collector.wait_for(pattern, timeout: timeout)
      return found.first if found

      raise Timeout::Error, failure_context("Timed out waiting for stderr matching #{pattern.inspect}")
    end

    def wait_for_worker_pids(phase:, count: @workers, timeout: 15, after_line: 0)
      pids = []
      cursor = after_line
      pattern = /PID: (\d+)\) booted in [.0-9]+s, phase: #{phase}/
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout

      while pids.size < count
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        raise Timeout::Error, failure_context("Timed out waiting for #{count} worker(s) in phase #{phase}") if remaining <= 0

        found = @stdout_collector.wait_for(pattern, timeout: remaining, start_index: cursor)
        raise Timeout::Error, failure_context("Server closed stdout waiting for workers in phase #{phase}") unless found

        line, cursor = found
        pids << line[pattern, 1].to_i
      end
      pids
    end

    def wait_for_control_server(timeout: 10)
      wait_for_stdout("* Starting control server on ", timeout: timeout)
      parse_boot_output
      @control_port || @control_path
    end

    def wait_for_restart(after_line:, timeout: 20)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      found = @stdout_collector.wait_for("Use Ctrl-C to stop", timeout: timeout, start_index: after_line)
      raise Timeout::Error, failure_context("Server did not reboot within #{timeout}s") unless found

      if @control
        remaining = [deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0.1].max
        control_found = @stdout_collector.wait_for("* Starting control server on ", timeout: remaining, start_index: after_line)
        raise Timeout::Error, failure_context("Control server did not restart") unless control_found
      end

      if @workers && @workers > 0
        remaining = [deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0.1].max
        @worker_pids = wait_for_worker_pids(phase: 0, count: @workers, timeout: remaining, after_line: after_line)
      end

      parse_boot_output(start_index: after_line)
      self
    end

    def stdout_line_count
      @stdout_collector ? @stdout_collector.lines.size : 0
    end

    def stderr_line_count
      @stderr_collector ? @stderr_collector.lines.size : 0
    end

    def stderr_since(line_count)
      @stderr_collector ? @stderr_collector.lines.drop(line_count).join : ""
    end

    def connect(port: nil, unix: false, unix_path: nil, ssl_context: nil)
      raw_socket =
        if unix || unix_path
          target_path = unix_path || @unix_path || raise("No unix socket bound on server")
          UNIXSocket.new(target_path.sub(/\A@/, "\0"))
        else
          target_port = port || (ssl_context ? @ssl_port : @port)
          raise "No TCP/SSL port bound on server" unless target_port

          tcp = TCPSocket.new(HOST, target_port)
          tcp.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1) if Socket.const_defined?(:TCP_NODELAY)
          if ssl_context
            ssl = OpenSSL::SSL::SSLSocket.new(tcp, ssl_context)
            ssl.sync_close = true
            ssl.connect
            ssl
          else
            tcp
          end
        end

      wire = WireSocket.new(raw_socket)
      @sockets << wire
      wire
    end

    def request(raw_http, port: nil, unix: false, unix_path: nil, ssl_context: nil, head_request: false, timeout: 10)
      socket = connect(port: port, unix: unix, unix_path: unix_path, ssl_context: ssl_context)
      socket.write(raw_http)
      socket.read_response(timeout: timeout, head_request: head_request)
    ensure
      socket&.close
    end

    def control_request(path, token: @control_token, headers: {}, timeout: 10)
      socket = connect_control
      query = token ? "#{path}#{path.include?('?') ? '&' : '?'}token=#{token}" : path
      req = +"GET #{query} HTTP/1.1\r\nHost: #{HOST}\r\nConnection: close\r\n"
      headers.each { |name, value| req << "#{name}: #{value}\r\n" }
      req << "\r\n"
      socket.write(req)
      socket.read_response(timeout: timeout)
    ensure
      socket&.close
    end

    def stats(timeout: 10)
      response = control_request("/stats", timeout: timeout)
      raise "Control /stats returned #{response.status_line}: #{response.body}" unless response.status == 200

      JSON.parse(response.body)
    end

    def send_signal(signal)
      Process.kill(signal, @pid)
    end

    def running?
      return false if @stopped || @pid.nil?

      result = Process.wait2(@pid, Process::WNOHANG)
      if result
        @exit_status = result.last
        @stopped = true
        return false
      end
      true
    rescue Errno::ECHILD
      @stopped = true
      false
    end

    def wait_for_exit(timeout: 15)
      return @exit_status if @stopped && @exit_status

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      loop do
        result = Process.wait2(@pid, Process::WNOHANG)
        if result
          @exit_status = result.last
          @stopped = true
          return @exit_status
        end

        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return nil if remaining <= 0

        sleep [remaining, 0.01].min
      end
    rescue Errno::ECHILD
      @stopped = true
      @exit_status
    end

    def stop(signal: :INT, timeout: 15, force: false)
      close_sockets

      if @pid && !@stopped
        if Puma::IS_WINDOWS && (@control_port || @control_path) && !force
          control_request("/stop") rescue nil
        else
          Process.kill(signal, @pid) rescue Errno::ESRCH
        end

        status = wait_for_exit(timeout: timeout)
        if status.nil?
          target = @pgid ? -@pgid : @pid
          Process.kill(:KILL, target) rescue Errno::ESRCH
          status = wait_for_exit(timeout: 5)
          @stopped = true
          raise Timeout::Error, failure_context("Server PID #{@pid} did not exit after #{signal}; sent SIGKILL") unless force
        end
      end

      @stdout_collector&.join
      @stderr_collector&.join
      @exit_status
    ensure
      FileUtils.rm_rf(@tmpdir) if @tmpdir && Dir.exist?(@tmpdir)
    end

    def failure_context(message)
      "#{message}\n--- STDOUT ---\n#{stdout}\n--- STDERR ---\n#{stderr}"
    end

    private

    def build_env
      env = {}
      @extra_env.each { |k, v| env[k.to_s] = v.nil? ? nil : v.to_s }
      env
    end

    def build_command
      puma_bin = ENV.fetch("PUMA_E2E_BIN", PUMA_BIN)
      cmd = [Gem.ruby]
      cmd << "--dev" if Puma::IS_JRUBY
      cmd.push("-I#{LIB_DIR}", puma_bin)
      cmd.concat(ENV["PUMA_E2E_EXTRA_ARGS"].split) if ENV["PUMA_E2E_EXTRA_ARGS"] && !ENV["PUMA_E2E_EXTRA_ARGS"].empty?

      cmd.push("-e", @environment) if @environment
      cmd.push("-w", @workers.to_s) if @workers && @workers > 0
      cmd.push("-t", @threads.to_s) if @threads

      append_bind_args(cmd)
      append_control_args(cmd)

      if @config_source
        config_file = File.expand_path(File.join(@tmpdir, "puma.rb"))
        File.write(config_file, @config_source)
        cmd.push("-C", config_file)
      end

      cmd.concat(@extra_argv)

      if @rackup_source
        rackup_file = File.expand_path(File.join(@tmpdir, "config.ru"))
        File.write(rackup_file, @rackup_source)
        cmd << rackup_file
      elsif @rackup_path
        cmd << (@chdir ? File.expand_path(@rackup_path) : @rackup_path)
      end

      cmd
    end

    def append_bind_args(cmd)
      case @bind
      when nil, false
        nil
      when :tcp
        cmd.push("-b", "tcp://#{HOST}:0")
      when :unix
        unix_file = File.join(@tmpdir, "puma.sock")
        @unix_path = @chdir ? File.expand_path(unix_file) : unix_file
        cmd.push("-b", "unix://#{@unix_path}")
      when Array
        @bind.each { |uri| cmd.push("-b", uri) }
      when String
        cmd.push("-b", @bind)
      else
        raise ArgumentError, "Unsupported bind option: #{@bind.inspect}"
      end
    end

    def append_control_args(cmd)
      return unless @control

      url =
        if @control == :unix
          control_file = File.join(@tmpdir, "control.sock")
          @control_path = @chdir ? File.expand_path(control_file) : control_file
          "unix://#{@control_path}"
        else
          "tcp://#{HOST}:0"
        end
      cmd.push("--control-url", url)
      cmd.push("--control-token", @control_token) if @control_token
    end

    def wait_until_booted
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @boot_timeout
      found = @stdout_collector.wait_for("Use Ctrl-C to stop", timeout: @boot_timeout)
      raise Timeout::Error, failure_context("Server did not boot within #{@boot_timeout}s") unless found

      if @control
        remaining = [deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0.1].max
        control_found = @stdout_collector.wait_for("* Starting control server on ", timeout: remaining)
        raise Timeout::Error, failure_context("Control server did not start") unless control_found
      end

      if @workers && @workers > 0
        remaining = [deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0.1].max
        @worker_pids = wait_for_worker_pids(phase: 0, count: @workers, timeout: remaining)
      end

      parse_boot_output
    end

    def parse_boot_output(start_index: 0)
      @stdout_collector.lines.drop(start_index).each do |line|
        if (match = /\* (?:Listening on|Inherited) (?:http|tcp):\/\/.+:(\d+)/.match(line))
          bound = match[1].to_i
          @ports << bound unless @ports.include?(bound)
          @port = bound if start_index > 0 || @port.nil?
        elsif (match = /\* (?:Listening on|Inherited) ssl:\/\/.+:(\d+)/.match(line))
          bound = match[1].to_i
          @ssl_ports << bound unless @ssl_ports.include?(bound)
          @ssl_port = bound if start_index > 0 || @ssl_port.nil?
        elsif (match = /\* (?:Listening on|Inherited) unix:\/\/(.+)/.match(line))
          @unix_path = match[1].strip if start_index > 0 || @unix_path.nil?
        elsif (match = /\* Starting control server on http:\/\/.+:(\d+)/.match(line))
          @control_port = match[1].to_i
        elsif (match = /\* Starting control server on unix:\/\/(.+)/.match(line))
          @control_path = match[1].strip
        end
      end
    end

    def connect_control
      if @control_path
        WireSocket.new(UNIXSocket.new(@control_path))
      elsif @control_port
        tcp = TCPSocket.new(HOST, @control_port)
        tcp.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1) if Socket.const_defined?(:TCP_NODELAY)
        WireSocket.new(tcp)
      else
        raise "Control server is not enabled on this server"
      end
    end

    def close_sockets
      @sockets.each(&:close)
      @sockets.clear
    end
  end

  # Test mixin providing explicit, scoped helpers without hidden instance state.
  module TestHelper
    def with_puma_server(config: nil, rackup: nil, rackup_source: nil, workers: 0, threads: "1:4", **options)
      server = BlackBox::Server.start(
        config: config,
        rackup: rackup,
        rackup_source: rackup_source,
        workers: workers,
        threads: threads,
        **options
      )
      yield server
    ensure
      server&.stop
    end

    def assert_lowercase_wire_headers(response)
      assert response.lowercase_header_names?,
        "Expected all wire response header names to be lowercase, got: #{response.header_lines.inspect}"
    end
  end
end

PumaTestParallelism.enable_io_oversubscription! if defined?(PumaTestParallelism)
