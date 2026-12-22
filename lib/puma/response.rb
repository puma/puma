# frozen_string_literal: true

require "time"
require_relative "io_buffer"

module Puma
  Thread.attr_accessor(:puma_io_buffer)

  #———————————————————————— DO NOT USE — this class is for internal use only ———


  # The methods here are included in Server, but are separated into this file.
  # All the methods here pertain to passing the request to the app, then
  # writing the response back to the client.
  #
  # None of the methods here are called externally, with the exception of
  # #handle_request, which is called in Server#process_client.
  # @version 5.0.3
  #
  module Response # :nodoc:
    class ResponseAfterHeadError < StandardError; end # :nodoc:

    # Single element array body: smaller bodies are written to io_buffer first,
    # then a single write from io_buffer. Larger sizes are written separately.
    # Also fixes max size of chunked file body read.
    BODY_LEN_MAX = 1_024 * 256

    # File body: smaller bodies are combined with io_buffer, then written to
    # socket. Larger bodies are written separately in chunks.
    IO_BODY_MAX = 1_024 * 64

    # Array body: elements are collected in io_buffer.  When io_buffer's size
    # exceeds value, they are written to the socket.
    IO_BUFFER_LEN_MAX = 1_024 * 512

    SOCKET_WRITE_ERR_MSG = "Socket timeout writing data"

    CUSTOM_STAT = 'CUSTOM'

    NOOP_EARLY_HINTS = ->(_headers){}
    private_constant :NOOP_EARLY_HINTS

    VALID_CONTENT_LENGTH_REGEX = /\A[0-9]+\z/
    private_constant :VALID_CONTENT_LENGTH_REGEX

    include Puma::Const

    # Takes the request contained in +client+, invokes the Rack application to construct
    # the response and writes it back to +client.io+.
    #
    # It'll return +:close+ when the connection is closed, this doesn't mean
    # that the response wasn't successful.
    #
    # It'll return +:keep_alive+ if the connection is a pipeline or keep-alive connection.
    # Which may contain additional requests.
    #
    # It'll return +:async+ if the connection remains open but will be handled
    # elsewhere, i.e. the connection has been hijacked by the Rack application.
    #
    # @param processor [Puma::ThreadPool::ProcessorThread]
    # @param client [Puma::Client]
    # @param requests [Integer]
    # @return [:close, :keep_alive, :async]
    def handle_request(processor, client, requests)
      env = client.env
      socket  = client.io   # io may be a MiniSSL::Socket
      app_body = nil
      error = nil

      return :close if closed_socket?(socket)

      write_pending_interim socket, client

      if @early_hints
        env[EARLY_HINTS] = if env[SERVER_PROTOCOL] == HTTP_10
          NOOP_EARLY_HINTS
        else
          lambda { |headers|
            begin
              unless (str = str_early_hints headers).empty?
                fast_write_str socket, "HTTP/1.1 103 Early Hints\r\n#{str}\r\n"
              end
            rescue ConnectionError => e
              @log_writer.debug_error e
              # noop, if we lost the socket we just won't send the early hints
            end
          }
        end
      end

      env["puma.mark_as_io_bound"] = -> { processor.mark_as_io_thread! }
      env["puma.connection_closed?"] = -> { closed_socket?(socket, include_half_closed: true) }

      begin
        status, headers, app_body = @thread_pool.with_force_shutdown do
          @app.call(env)
        end

        # app_body needs to always be closed, hold value in case lowlevel_error
        # is called
        res_body = app_body

        # full hijack, app called env['rack.hijack']
        return :async if client.hijacked

        status = status.to_i

        if status == -1
          unless headers.empty? and res_body == []
            raise "async response must have empty headers and body"
          end

          return :async
        end

        unless status.between?(100, 999)
          raise "Invalid response status: #{status}"
        end
      rescue ThreadPool::ForceShutdown => error
        @log_writer.unknown_error error, client, "Rack app"
        @log_writer.log "Detected force shutdown of a thread"

        if client.hijacked
          report_lowlevel_error(error, env, 503)
          return :async
        end

        status, headers, res_body = lowlevel_error(error, env, 503)
      rescue Exception => error # rubocop:disable Lint/RescueException -- Rack app invocation boundary; convert any app failure into a 500 response
        @log_writer.unknown_error error, client, "Rack app"

        if client.hijacked
          report_lowlevel_error(error, env, 500)
          return :async
        end

        status, headers, res_body = lowlevel_error(error, env, 500)
      end
      begin
        prepare_response(status, headers, res_body, requests, client)
      rescue ResponseAfterHeadError => e
        error = e.cause
        :close
      rescue Exception => error # rubocop:disable Lint/RescueException -- Capture any exception for rack.response_finished callbacks before re-raising
        raise
      ensure
        if !res_body.equal?(app_body) && res_body.respond_to?(:close)
          begin
            res_body.close
          rescue StandardError => e # rubocop:disable Puma/NoRescueStandardError -- Lowlevel error body#close boundary; must not escape or skip app_body.close / rack.response_finished
            error ||= e
            @log_writer.unknown_error e, client, "Rack app"
          end
        end
      end
    ensure
      if app_body.respond_to? :close
        begin
          app_body.close
        rescue StandardError => e # rubocop:disable Puma/NoRescueStandardError -- User-supplied body#close boundary; response already sent, must not escape or skip rack.response_finished
          error ||= e
          @log_writer.unknown_error e, client, "Rack app"
          report_lowlevel_error(e, env)
        end
      end
      client&.tempfile_close
      if (after_reply = env[RACK_AFTER_REPLY]) && !after_reply.empty?
        unless @after_reply_warned
          @after_reply_warned = true
          warn "rack.after_reply is deprecated and will be removed in Puma v9. Use rack.response_finished instead."
        end
        after_reply.each do |o|
          begin
            o.call
          rescue StandardError => e # rubocop:disable Puma/NoRescueStandardError -- User-supplied rack.after_reply callback boundary
            @log_writer.debug_error e
          end
        end
      end

      if response_finished = env[RACK_RESPONSE_FINISHED]
        response_finished.reverse_each do |o|
          begin
            o.call(env, status, headers, error)
          rescue StandardError => e # rubocop:disable Puma/NoRescueStandardError -- User-supplied rack.response_finished callback boundary
            @log_writer.debug_error e
          end
        end
      end
    end

    # Assembles the headers and prepares the body for actually sending the
    # response via `#fast_write_response`.
    #
    # @param status [Integer] the status returned by the Rack application
    # @param headers [Hash] the headers returned by the Rack application
    # @param res_body [Array] the body returned by the Rack application or
    #   a call to `Server#lowlevel_error`
    # @param requests [Integer] number of inline requests handled
    # @param client [Puma::Client]
    # @return [:close, :keep_alive, :async]
    def prepare_response(status, headers, res_body, requests, client)
      env = client.env
      socket = client.io
      clean = false
      if @fiber_per_request
        io_buffer = IOBuffer.new
      else
        thread = Thread.current
        if (io_buffer = thread.puma_io_buffer)
          thread.puma_io_buffer = nil
        else
          io_buffer = IOBuffer.new
        end
      end

      return :close if closed_socket?(socket)

      write_pending_interim socket, client

      # Close the connection after a reasonable number of inline requests
      force_keep_alive = @enable_keep_alives && client.requests_served < @max_keep_alive

      resp_info = str_headers(env, status, headers, io_buffer, force_keep_alive)

      close_body = false
      response_hijack = nil
      content_length = resp_info[:content_length]
      bounded_length = content_length
      keep_alive     = resp_info[:keep_alive]

      if res_body.respond_to?(:each) && !resp_info[:response_hijack]
        # below converts app_body into body, dependent on app_body's characteristics, and
        # content_length will be set if it can be determined
        if !content_length && !resp_info[:transfer_encoding] && status != 204 && status != 304
          if res_body.respond_to?(:to_ary) && (array_body = res_body.to_ary) &&
              array_body.is_a?(Array)
            body = array_body.compact
            content_length = body.sum(&:bytesize)
          elsif res_body.is_a?(File) && res_body.respond_to?(:size)
            body = res_body
            content_length = bounded_length = body.size
          elsif res_body.respond_to?(:to_path) && (fn = res_body.to_path) &&
              File.readable?(fn)
            body = File.open fn, 'rb'
            close_body = true
            content_length = bounded_length = body.size
          else
            body = res_body
          end
        elsif !res_body.is_a?(::File) && res_body.respond_to?(:to_path) &&
            (fn = res_body.to_path) && File.readable?(fn)
          body = File.open fn, 'rb'
          close_body = true
          content_length = bounded_length = body.size
        elsif !res_body.is_a?(::File) && res_body.respond_to?(:filename) &&
            res_body.respond_to?(:bytesize) && File.readable?(fn = res_body.filename)
          # Sprockets::Asset
          content_length = bounded_length = res_body.bytesize unless content_length
          if (body_str = res_body.to_hash[:source])
            body = [body_str]
          else                           # avoid each and use a File object
            body = File.open fn, 'rb'
            close_body = true
          end
        else
          body = res_body
        end
      else
        # partial hijack, from Rack spec:
        #   Servers must ignore the body part of the response tuple when the
        #   rack.hijack response header is present.
        response_hijack = resp_info[:response_hijack] || res_body
      end

      line_ending = LINE_END

      http_10_keep_alive = resp_info[:http_10_keep_alive]
      if http_10_keep_alive && !resp_info[:no_body] && !content_length && !response_hijack
        # a body of unknown length can only be delimited by closing the
        # connection (RFC 9112 §6.3), so it cannot be kept alive
        keep_alive = http_10_keep_alive = false
      end
      io_buffer << CONNECTION_KEEP_ALIVE if http_10_keep_alive

      if resp_info[:no_body]
        # 101 (Switching Protocols) with response_hijack hands the socket to the app
        unless status == 101 && response_hijack
          if status == 205
            io_buffer.append CONTENT_LENGTH_S, "0", line_ending
          elsif content_length && status != 204 && status >= 200
            io_buffer.append CONTENT_LENGTH_S, content_length.to_s, line_ending
          end

          io_buffer << LINE_END
          fast_write_str socket, io_buffer.read_and_reset
          clean = true

          socket.flush
          return status == 101 ? :close : (keep_alive ? :keep_alive : :close)
        end
      else
        if content_length
          io_buffer.append CONTENT_LENGTH_S, content_length.to_s, line_ending
          chunked = false
        elsif !response_hijack && resp_info[:allow_chunked]
          io_buffer << TRANSFER_ENCODING_CHUNKED
          chunked = true
        end
      end

      io_buffer << line_ending

      # partial hijack, we write headers, then hand the socket to the app via
      # response_hijack.call
      if response_hijack
        flush_io_buffer socket, io_buffer, resp_info
        clean = true
        socket.flush
        response_hijack.call socket
        return :async
      end

      write_status = fast_write_response socket, body, io_buffer, chunked, bounded_length, resp_info
      clean = true

      if write_status == :truncated
        report_lowlevel_error(
          StandardError.new("Response body exceeded declared Content-Length (#{content_length} bytes); truncated"),
          env
        )
      end

      # if we're shutting down, close keep_alive connections
      !shutting_down? && keep_alive && write_status != :incomplete ? :keep_alive : :close
    rescue ConnectionError, EOFError
      raise
    rescue StandardError => e # rubocop:disable Puma/NoRescueStandardError -- Rack response body streaming boundary (executes user body#each)
      raise unless resp_info && resp_info[:head_sent]

      @log_writer.unknown_error e, client, "Rack app"
      report_lowlevel_error(e, env)
      raise ResponseAfterHeadError
    ensure
      body.close if close_body
      if thread && io_buffer
        io_buffer.reset unless clean
        thread.puma_io_buffer ||= io_buffer
      end
    end

    def flush_io_buffer(socket, io_buffer, resp_info)
      resp_info[:head_sent] = true
      fast_write_str socket, io_buffer.read_and_reset
    end
    private :flush_io_buffer

    def write_pending_interim(socket, client)
      pending = client.take_pending_write
      fast_write_str socket, pending if pending
    end
    private :write_pending_interim

    # Used to write 'early hints', 'no body' responses, 'hijacked' responses,
    # and body segments (called by `fast_write_response`).
    # Writes a string to a socket (normally `Client#io`) using `write_nonblock`.
    # Large strings may not be written in one pass, especially if `io` is a
    # `MiniSSL::Socket`.
    # @param socket [#write_nonblock] the request/response socket
    # @param str [String] the string written to the io
    # @raise [ConnectionError]
    #
    def fast_write_str(socket, str)
      n = 0
      byte_size = str.bytesize
      while n < byte_size
        begin
          n += socket.write_nonblock(n.zero? ? str : str.byteslice(n..-1))
        rescue Errno::EAGAIN, Errno::EWOULDBLOCK
          unless socket.wait_writable WRITE_TIMEOUT
            raise ConnectionError, SOCKET_WRITE_ERR_MSG
          end
          retry
        rescue  Errno::EPIPE, SystemCallError, IOError
          raise ConnectionError, SOCKET_WRITE_ERR_MSG
        end
      end
    end

    # Used to write headers and body.
    # Writes to a socket (normally `Client#io`) using `#fast_write_str`.
    # Accumulates `body` items into `io_buffer`, then writes to socket.
    # @param socket [#write] the response socket
    # @param body [Enumerable, File] the body object
    # @param io_buffer [Puma::IOBuffer] contains headers
    # @param chunked [Boolean]
    # @param content_length [Integer, nil]
    # @raise [ConnectionError]
    #
    def each_bounded_part(body, content_length)
      remaining = content_length
      truncated = false
      body.each do |part|
        next if part.nil? || (byte_size = part.bytesize).zero?
        if remaining
          if remaining <= 0
            truncated = true
            break
          end
          if byte_size > remaining
            part = part.byteslice(0, remaining)
            byte_size = remaining
            truncated = true
          end
          remaining -= byte_size
        end
        yield part
      end
      [remaining, truncated]
    end
    private :each_bounded_part

    def fast_write_response(socket, body, io_buffer, chunked, content_length, resp_info)
      remaining = content_length
      truncated = false
      corked = false
      if body.is_a?(::File) && content_length && body.respond_to?(:read)
        if content_length <= IO_BODY_MAX
          if (data = body.read(content_length))
            io_buffer.write data
            remaining -= data.bytesize
          end
          flush_io_buffer socket, io_buffer, resp_info
        else
          cork_socket socket
          corked = true
          flush_io_buffer socket, io_buffer, resp_info
          while remaining > 0 && (chunk = body.read([remaining, BODY_LEN_MAX].min))
            fast_write_str socket, chunk
            remaining -= chunk.bytesize
          end
        end
      elsif body.is_a?(::Array) && body.length == 1
        body_first = nil
        # using body_first = body.first causes issues?
        body.each { |str| body_first ||= str }

        if body_first.is_a?(::String)
          if remaining && body_first.bytesize > remaining
            body_first = body_first.byteslice(0, remaining)
            truncated = true
          end
          remaining -= body_first.bytesize if remaining
        end

        if body_first.is_a?(::String) && body_first.bytesize < BODY_LEN_MAX
          # smaller body, write to io_buffer first
          io_buffer.write body_first
          flush_io_buffer socket, io_buffer, resp_info
        else
          # large body, write both header & body to socket
          if body_first
            cork_socket socket
            corked = true
          end
          flush_io_buffer socket, io_buffer, resp_info
          fast_write_str socket, body_first if body_first
        end
      elsif body.is_a?(::Array)
        # for array bodies, flush io_buffer to socket when size is greater than
        # IO_BUFFER_LEN_MAX
        if chunked
          body.each do |part|
            next if (byte_size = part.bytesize).zero?
            io_buffer.append byte_size.to_s(16), LINE_END, part, LINE_END
            if io_buffer.length > IO_BUFFER_LEN_MAX
              cork_socket socket unless corked
              corked = true
              flush_io_buffer socket, io_buffer, resp_info
            end
          end
          io_buffer.write CLOSE_CHUNKED
        elsif content_length
          remaining, truncated = each_bounded_part(body, content_length) do |part|
            io_buffer.write part
            if io_buffer.length > IO_BUFFER_LEN_MAX
              cork_socket socket unless corked
              corked = true
              flush_io_buffer socket, io_buffer, resp_info
            end
          end
        else
          body.each do |part|
            next if part.nil? || part.bytesize.zero?
            io_buffer.write part
            if io_buffer.length > IO_BUFFER_LEN_MAX
              cork_socket socket unless corked
              corked = true
              flush_io_buffer socket, io_buffer, resp_info
            end
          end
        end
        # may write last body part for non-chunked, also headers if array is empty
        flush_io_buffer(socket, io_buffer, resp_info) unless io_buffer.length.zero?
      else
        # for enum bodies
        if chunked
          empty_body = true
          body.each do |part|
            next if part.nil? || (byte_size = part.bytesize).zero?
            io_buffer.append byte_size.to_s(16), LINE_END, part, LINE_END
            if empty_body
              empty_body = false
              cork_socket socket
              corked = true
              resp_info[:head_sent] = true
            end
            fast_write_str socket, io_buffer.read_and_reset
          end
          if empty_body
            io_buffer << CLOSE_CHUNKED
            flush_io_buffer socket, io_buffer, resp_info
          else
            fast_write_str socket, CLOSE_CHUNKED
          end
        else
          cork_socket socket
          corked = true
          flush_io_buffer socket, io_buffer, resp_info
          remaining, truncated = each_bounded_part(body, content_length) do |part|
            fast_write_str socket, part
          end
        end
      end
      socket.flush
      uncork_socket socket if corked
      if truncated
        :truncated
      elsif remaining && remaining > 0
        :incomplete
      else
        :complete
      end
    rescue Errno::EAGAIN, Errno::EWOULDBLOCK
      raise ConnectionError, SOCKET_WRITE_ERR_MSG
    rescue  Errno::EPIPE, SystemCallError, IOError
      raise ConnectionError, SOCKET_WRITE_ERR_MSG
    end

    private :fast_write_str, :fast_write_response

    # @param header_key [#to_s]
    # @return [Boolean]
    #
    def illegal_header_key?(header_key)
      ILLEGAL_HEADER_KEY_REGEX.match?(header_key.to_s)
    end

    # @param header_value [#to_s]
    # @return [Boolean]
    #
    def illegal_header_value?(header_value)
      ILLEGAL_HEADER_VALUE_REGEX.match?(header_value.to_s)
    end

    # Used in the lambda for env[ `Puma::Const::EARLY_HINTS` ]
    # @param headers [Hash] the headers returned by the Rack application
    # @return [String]
    # @version 5.0.3
    #
    def str_early_hints(headers)
      eh_str = +""
      headers.each_pair do |k, vs|
        next if illegal_header_key?(k)

        key = k.downcase
        if vs.is_a?(::Array)
          vs.each do |v|
            next if illegal_header_value?(v)
            eh_str << "#{key}: #{v}\r\n"
          end
        elsif vs.respond_to?(:to_s) && !vs.to_s.empty?
          vs.to_s.split(NEWLINE).each do |v|
            next if illegal_header_value?(v)
            eh_str << "#{key}: #{v}\r\n"
          end
        end
      end
      eh_str.freeze
    end
    private :str_early_hints

    # @param status [Integer] status from the app
    # @return [String] the text description from Puma::HTTP_STATUS_CODES
    #
    def fetch_status_code(status)
      HTTP_STATUS_CODES.fetch(status) { CUSTOM_STAT }
    end
    private :fetch_status_code

    def request_has_close?(env)
      return false unless (conn = env[HTTP_CONNECTION])

      conn = conn.downcase
      conn.include?(CLOSE) && conn.split(",").any? { |option| option.strip == CLOSE }
    end
    private :request_has_close?

    # Processes and write headers to the IOBuffer.
    # @param env [Hash] see Puma::Client#env, from request
    # @param status [Integer] the status returned by the Rack application
    # @param headers [Hash] the headers returned by the Rack application
    # @param io_buffer [Puma::IOBuffer] modified in place
    # @param force_keep_alive [Boolean] 'anded' with keep_alive, based on system
    #   status and `@max_keep_alive`
    # @return [Hash] resp_info
    # @version 5.0.3
    #
    def str_headers(env, status, headers, io_buffer, force_keep_alive)

      line_ending = LINE_END
      colon = COLON

      resp_info = {}
      resp_info[:no_body] = env[REQUEST_METHOD] == HEAD

      proto = env[SERVER_PROTOCOL]
      http_11 = proto == HTTP_11 || status == 505 || (proto != HTTP_10 && proto&.start_with?('HTTP/1.'))
      if http_11
        resp_info[:allow_chunked] = true
        resp_info[:keep_alive] = !request_has_close?(env)

        # An optimization. The most common response is 200, so we can
        # reply with the proper 200 status without having to compute
        # the response header.
        #
        if status == 200
          io_buffer << HTTP_11_200
        else
          io_buffer.append "#{HTTP_11} #{status} ", fetch_status_code(status), line_ending

          resp_info[:no_body] ||= status < 200 || STATUS_WITH_NO_ENTITY_BODY[status]
        end
      else
        resp_info[:allow_chunked] = false
        conn = env[HTTP_CONNECTION]
        resp_info[:keep_alive] = conn ? conn.downcase == KEEP_ALIVE : false

        # Same optimization as above for HTTP/1.1
        #
        if status == 200
          io_buffer << HTTP_10_200
        else
          io_buffer.append "HTTP/1.0 #{status} ",
                       fetch_status_code(status), line_ending

          resp_info[:no_body] ||= status < 200 || STATUS_WITH_NO_ENTITY_BODY[status]
        end
      end

      # regardless of what the client wants, we always close the connection
      # if running without request queueing
      resp_info[:keep_alive] &&= @queue_requests

      # see prepare_response
      resp_info[:keep_alive] &&= force_keep_alive

      resp_info[:response_hijack] = nil
      has_date = false
      has_connection_close = false
      has_transfer_encoding = false

      headers.each do |k, vs|
        next if illegal_header_key?(k)

        key = k.downcase
        case key
        when "content-length"
          if vs.is_a?(::Array)
            next if vs.empty? || vs.uniq.size != 1
            vs = vs.first
          end
          if vs.is_a?(::Integer)
            resp_info[:content_length] = vs if vs >= 0
          elsif vs.is_a?(::String) && VALID_CONTENT_LENGTH_REGEX.match?(vs)
            resp_info[:content_length] = vs.to_i
          end
          next
        when "transfer-encoding"
          next unless !has_transfer_encoding && vs.is_a?(::String) && vs.downcase == CHUNKED
          next if status == 204 || status == 205 || status == 304 || status < 200
          has_transfer_encoding = true
          resp_info[:transfer_encoding] = vs
          next
        when "rack.hijack"
          resp_info[:response_hijack] = vs
          next
        when "date"
          has_date = true
        when "connection"
          if status != 101
            vals = vs.is_a?(::Array) ? vs : [vs.to_s]
            if vals.any? { |v| v.downcase.split(",").any? { |opt| opt.strip == CLOSE } }
              resp_info[:keep_alive] = false
              has_connection_close = true
            end
          end
        when "status"
          next
        else
          next if key.start_with?("rack.")
        end

        if vs.is_a?(::String) && (vs.empty? || !illegal_header_value?(vs))
          io_buffer.append key, colon, vs, line_ending
          next
        end

        ary = if vs.is_a?(::Array) && !vs.empty?
          vs
        elsif vs.respond_to?(:to_s) && !vs.to_s.empty?
          vs.to_s.split NEWLINE
        else
          nil
        end
        if ary
          ary.each do |v|
            next if illegal_header_value?(v)
            io_buffer.append key, colon, v, line_ending
          end
        else
          io_buffer.append key, colon, line_ending
        end
      end

      if has_transfer_encoding
        if resp_info[:content_length]
          resp_info[:transfer_encoding] = nil
        elsif !http_11
          raise "Invalid response: transfer-encoding: chunked requires an HTTP/1.1 request, got #{proto}"
        else
          resp_info[:allow_chunked] = false
          io_buffer << TRANSFER_ENCODING_CHUNKED
        end
      end

      # RFC 9110 §6.6.1: an origin server with a clock MUST send a Date header
      # in 2xx/3xx/4xx responses and MUST NOT send one in 1xx responses
      io_buffer << cached_date_header if @date_header && !has_date && status >= 200

      # HTTP/1.1 & 1.0 assume different defaults:
      # - HTTP 1.0 assumes the connection will be closed if not specified
      # - HTTP 1.1 assumes the connection will be kept alive if not specified.
      # Only set the header if we're doing something which is not the default
      # for this protocol version
      # HTTP/1.0 keep-alive is written by prepare_response, which knows whether
      # the body can be delimited without closing the connection
      io_buffer << CONNECTION_CLOSE if http_11 && !resp_info[:keep_alive] && !has_connection_close
      resp_info[:http_10_keep_alive] = !http_11 && resp_info[:keep_alive]
      resp_info
    end
    private :str_headers

    def cached_date_header
      sec = Process.clock_gettime(Process::CLOCK_REALTIME, :second)
      thread = Thread.current
      if thread.thread_variable_get(:puma_date_sec) == sec
        thread.thread_variable_get(:puma_date_header)
      else
        header = -"date: #{Time.at(sec).utc.httpdate}\r\n"
        thread.thread_variable_set(:puma_date_sec, sec)
        thread.thread_variable_set(:puma_date_header, header)
      end
    end
    private :cached_date_header
  end
end
