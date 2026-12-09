# frozen_string_literal: true

require "time"

module Puma
  Thread.attr_accessor(:puma_date_sec, :puma_date_header)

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

    HAS_C_FLUSH_SOCKET = defined?(Puma::IOBuffer) && Puma::IOBuffer.method_defined?(:flush_to_socket)
    HAS_C_RESPONSE_HELPERS = defined?(Puma::IOBuffer) && Puma::IOBuffer.method_defined?(:write_array)
    RESP_SPECIAL_MASK = Const::RESP_HAS_CL | Const::RESP_HAS_TE | Const::RESP_HAS_HIJACK
    NEVER_CLOSED_PROC = -> { false }.freeze
    NIL_MARK_AS_IO_BOUND_PROC = -> { nil.mark_as_io_thread! }.freeze
    NOOP_EARLY_HINTS = ->(_headers){}
    private_constant :HAS_C_FLUSH_SOCKET, :HAS_C_RESPONSE_HELPERS, :RESP_SPECIAL_MASK,
                     :NEVER_CLOSED_PROC, :NIL_MARK_AS_IO_BOUND_PROC, :NOOP_EARLY_HINTS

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
      io_buffer = client.io_buffer
      socket  = client.io   # io may be a MiniSSL::Socket
      app_body = nil
      error = nil

      return :close if @can_check_closed_socket && closed_socket?(socket)

      write_pending_interim socket, client if client.pending_write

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

      env[PUMA_MARK_AS_IO_BOUND] = if processor.respond_to?(:mark_as_io_bound_proc)
        processor.mark_as_io_bound_proc
      elsif processor.nil?
        NIL_MARK_AS_IO_BOUND_PROC
      else
        -> { processor.mark_as_io_thread! }
      end
      env[PUMA_CONNECTION_CLOSED] = @can_check_closed_socket ? client.connection_closed_proc(self) : NEVER_CLOSED_PROC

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

        status, headers, res_body = lowlevel_error(error, env, 503)
      rescue Exception => error
        @log_writer.unknown_error error, client, "Rack app"

        status, headers, res_body = lowlevel_error(error, env, 500)
      end
      begin
        prepare_response(status, headers, res_body, requests, client)
      rescue Exception => error
        raise
      end
    ensure
      io_buffer.reset unless io_buffer.empty?
      app_body.close if app_body.respond_to? :close
      client&.tempfile_close
      if (after_reply = env[RACK_AFTER_REPLY]) && !after_reply.empty?
        after_reply.each do |o|
          begin
            o.call
          rescue StandardError => e
            @log_writer.debug_error e
          end
        end
      end

      if (response_finished = env[RACK_RESPONSE_FINISHED]) && !response_finished.empty?
        response_finished.reverse_each do |o|
          begin
            o.call(env, status, headers, error)
          rescue StandardError => e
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
      io_buffer = client.io_buffer

      return :close if @can_check_closed_socket && closed_socket?(socket)

      write_pending_interim socket, client if client.pending_write

      # Close the connection after a reasonable number of inline requests
      force_keep_alive = @enable_keep_alives && client.requests_served < @max_keep_alive

      # Rack middleware may rewrite the request method or protocol.
      no_body = env[REQUEST_METHOD] == HEAD
      proto = env[SERVER_PROTOCOL]
      http_11 = proto == HTTP_11 || status == 505 || (proto != HTTP_10 && proto&.start_with?('HTTP/1.'))

      if status != 200
        no_body ||= status < 200 || STATUS_WITH_NO_ENTITY_BODY[status]
      end

      if http_11
        allow_chunked = true
        if !force_keep_alive || !@queue_requests
          keep_alive = false
        else
          keep_alive = !request_has_close?(env)
        end
      else
        allow_chunked = false
        if !force_keep_alive || !@queue_requests
          keep_alive = false
        else
          conn = env[HTTP_CONNECTION]
          keep_alive = conn ? (conn == KEEP_ALIVE || conn == "Keep-Alive" || conn.casecmp?(KEEP_ALIVE)) : false
        end
      end

      resp_flags = nil
      if client.c_io_buffer && headers.instance_of?(::Hash)
        resp_flags = io_buffer.write_response_headers(
          status, headers, HTTP_STATUS_CODES, http_11, @date_header, status < 200
        )
      end

      if resp_flags
        if (resp_flags & RESP_SPECIAL_MASK) == 0
          content_length = nil
          has_transfer_encoding = false
          response_hijack_hdr = nil
        else
          content_length = (resp_flags & RESP_HAS_CL) != 0 ? io_buffer.last_content_length : nil
          has_transfer_encoding = (resp_flags & RESP_HAS_TE) != 0
          if has_transfer_encoding
            allow_chunked = false
            content_length = nil
          end
          response_hijack_hdr = (resp_flags & RESP_HAS_HIJACK) != 0 ? io_buffer.last_hijack : nil
        end
      else
        io_buffer.reset if client.c_io_buffer && !io_buffer.empty?
        special = write_headers_ruby(status, headers, io_buffer, http_11)
        if special
          content_length, has_transfer_encoding, response_hijack_hdr = special
          allow_chunked = false if has_transfer_encoding
        else
          content_length = nil
          has_transfer_encoding = false
          response_hijack_hdr = nil
        end
      end

      close_body = false
      response_hijack = nil

      if !response_hijack_hdr && res_body.instance_of?(::Array)
        if !content_length && !has_transfer_encoding && status != 204 && status != 304
          if res_body.length == 1 && (first = res_body[0]).instance_of?(::String)
            body = res_body
            content_length = first.bytesize
          elsif client.c_io_buffer && HAS_C_RESPONSE_HELPERS && (cl = io_buffer.array_body_bytesize(res_body))
            body = res_body
            content_length = cl
          else
            body = res_body.compact
            content_length = body.sum(&:bytesize)
          end
        else
          body = res_body
        end
      elsif res_body.respond_to?(:each) && !response_hijack_hdr
        # below converts app_body into body, dependent on app_body's characteristics, and
        # content_length will be set if it can be determined
        if !content_length && !has_transfer_encoding && status != 204 && status != 304
          if res_body.respond_to?(:to_ary) && (array_body = res_body.to_ary) &&
              array_body.is_a?(Array)
            body = array_body.compact
            content_length = body.sum(&:bytesize)
          elsif res_body.is_a?(File) && res_body.respond_to?(:size)
            body = res_body
            content_length = body.size
          elsif res_body.respond_to?(:to_path) && (fn = res_body.to_path) &&
              File.readable?(fn)
            body = File.open fn, 'rb'
            close_body = true
            content_length = body.size
          else
            body = res_body
          end
        elsif !res_body.is_a?(::File) && res_body.respond_to?(:to_path) &&
            (fn = res_body.to_path) && File.readable?(fn)
          body = File.open fn, 'rb'
          close_body = true
          content_length = body.size
        elsif !res_body.is_a?(::File) && res_body.respond_to?(:filename) &&
            res_body.respond_to?(:bytesize) && File.readable?(fn = res_body.filename)
          # Sprockets::Asset
          content_length = res_body.bytesize unless content_length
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
        response_hijack = response_hijack_hdr || res_body
      end

      http_10_keep_alive = !http_11 && keep_alive
      if http_10_keep_alive && !no_body && !content_length &&
          !has_transfer_encoding && !response_hijack
        # a body of unknown length can only be delimited by closing the
        # connection (RFC 9112 §6.3), so it cannot be kept alive
        keep_alive = http_10_keep_alive = false
      end

      if no_body && status != 101
        # 101 (Switching Protocols) doesn't return here or have content_length,
        # it should be using `response_hijack`
        cl_to_write = content_length && status != 204 ? content_length : nil
        if resp_flags
          io_buffer.finish_headers(cl_to_write, keep_alive, http_11, false, resp_flags)
        else
          io_buffer << CONNECTION_CLOSE if http_11 && !keep_alive
          io_buffer << CONNECTION_KEEP_ALIVE if http_10_keep_alive
          if cl_to_write
            io_buffer.append CONTENT_LENGTH_S, cl_to_write.to_s, LINE_END
          end
          io_buffer << LINE_END
        end

        if client.c_flush_socket && client.plain_socket
          unless flush_response_buffer(socket, io_buffer)
            fast_write_str socket, io_buffer.read_and_reset
          end
        else
          fast_write_str socket, io_buffer.read_and_reset
          socket.flush unless client.plain_socket
        end
        return keep_alive ? :keep_alive : :close
      end

      if no_body
        cl_to_write = nil
        chunked = false
      elsif content_length
        cl_to_write = content_length
        chunked = false
      elsif !response_hijack && allow_chunked
        cl_to_write = nil
        chunked = true
      else
        cl_to_write = nil
        chunked = false
      end

      if resp_flags
        io_buffer.finish_headers(cl_to_write, keep_alive, http_11, chunked, resp_flags)
      else
        io_buffer << CONNECTION_CLOSE if http_11 && !keep_alive
        io_buffer << CONNECTION_KEEP_ALIVE if http_10_keep_alive
        if cl_to_write
          io_buffer.append CONTENT_LENGTH_S, cl_to_write.to_s, LINE_END
        elsif chunked
          io_buffer << TRANSFER_ENCODING_CHUNKED
        end
        io_buffer << LINE_END
      end

      # partial hijack, we write headers, then hand the socket to the app via
      # response_hijack.call
      if response_hijack
        fast_write_str socket, io_buffer.read_and_reset
        socket.flush unless client.plain_socket
        response_hijack.call socket
        return :async
      end

      fast_write_response socket, body, io_buffer, chunked, content_length

      # if we're shutting down, close keep_alive connections
      !shutting_down? && keep_alive ? :keep_alive : :close
    ensure
      body.close if close_body
    end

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
      byte_size = str.bytesize
      return if byte_size == 0

      begin
        written = socket.write_nonblock(str, exception: false)
        return if written == byte_size

        if written == :wait_writable
          unless socket.wait_writable WRITE_TIMEOUT
            raise ConnectionError, SOCKET_WRITE_ERR_MSG
          end
          n = 0
        else
          n = written
        end
      rescue Errno::EAGAIN, Errno::EWOULDBLOCK
        unless socket.wait_writable WRITE_TIMEOUT
          raise ConnectionError, SOCKET_WRITE_ERR_MSG
        end
        n = 0
      rescue Errno::EPIPE, SystemCallError, IOError
        raise ConnectionError, SOCKET_WRITE_ERR_MSG
      end

      while n < byte_size
        begin
          written = socket.write_nonblock(n == 0 ? str : str.byteslice(n, byte_size - n), exception: false)
          if written == :wait_writable
            unless socket.wait_writable WRITE_TIMEOUT
              raise ConnectionError, SOCKET_WRITE_ERR_MSG
            end
            next
          end
          n += written
        rescue Errno::EAGAIN, Errno::EWOULDBLOCK
          unless socket.wait_writable WRITE_TIMEOUT
            raise ConnectionError, SOCKET_WRITE_ERR_MSG
          end
          retry
        rescue Errno::EPIPE, SystemCallError, IOError
          raise ConnectionError, SOCKET_WRITE_ERR_MSG
        end
      end
    end

    def flush_response_buffer(socket, io_buffer, body = nil)
      io_buffer.flush_to_socket(socket, body, WRITE_TIMEOUT)
    rescue SystemCallError, IOError
      raise ConnectionError, SOCKET_WRITE_ERR_MSG
    end
    private :flush_response_buffer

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
    def fast_write_response(socket, body, io_buffer, chunked, content_length)
      if body.instance_of?(::Array) && body.length == 1
        body_first = body[0]
        if body_first.is_a?(::String)
          if body_first.bytesize < BODY_LEN_MAX
            if HAS_C_RESPONSE_HELPERS && io_buffer.instance_of?(::Puma::IOBuffer)
              if HAS_C_FLUSH_SOCKET &&
                  (socket.instance_of?(::TCPSocket) || (HAS_UNIX_SOCKET && socket.instance_of?(::UNIXSocket)))
                return if flush_response_buffer(socket, io_buffer, body_first)
              end
              fast_write_str socket, io_buffer.read_and_reset_with(body_first)
            else
              io_buffer.write body_first
              fast_write_str socket, io_buffer.read_and_reset
            end
          else
            cork_socket socket
            fast_write_str socket, io_buffer.read_and_reset
            fast_write_str socket, body_first
            uncork_socket socket
          end
          socket.flush unless socket.instance_of?(::TCPSocket)
          return
        end
      end

      corked = false
      if body.is_a?(::File) && content_length && body.respond_to?(:read)
        if content_length <= IO_BODY_MAX
          file_data = body.read(content_length)
          if HAS_C_RESPONSE_HELPERS && io_buffer.instance_of?(::Puma::IOBuffer)
            if HAS_C_FLUSH_SOCKET &&
                (socket.instance_of?(::TCPSocket) || (HAS_UNIX_SOCKET && socket.instance_of?(::UNIXSocket)))
              return if flush_response_buffer(socket, io_buffer, file_data)
            end
            fast_write_str socket, io_buffer.read_and_reset_with(file_data)
          else
            io_buffer.write file_data
            fast_write_str socket, io_buffer.read_and_reset
          end
        else
          cork_socket socket
          corked = true
          fast_write_str socket, io_buffer.read_and_reset
          remaining = content_length
          while remaining > 0 && (chunk = body.read([remaining, BODY_LEN_MAX].min))
            fast_write_str socket, chunk
            remaining -= chunk.bytesize
          end
        end
      elsif body.is_a?(::Array) && body.length == 1
        body_first = nil
        # using body_first = body.first causes issues?
        body.each { |str| body_first ||= str }

        if body_first.is_a?(::String) && body_first.bytesize < BODY_LEN_MAX
          # smaller body, write to io_buffer first
          io_buffer.write body_first
          fast_write_str socket, io_buffer.read_and_reset
        else
          # large body, write both header & body to socket
          cork_socket socket
          corked = true
          fast_write_str socket, io_buffer.read_and_reset
          fast_write_str socket, body_first
        end
      elsif body.is_a?(::Array)
        # for array bodies, flush io_buffer to socket when size is greater than
        # IO_BUFFER_LEN_MAX
        if chunked
          if HAS_C_RESPONSE_HELPERS && io_buffer.instance_of?(::Puma::IOBuffer)
            body.each do |part|
              next unless io_buffer.write_chunked(part)
              if io_buffer.length > IO_BUFFER_LEN_MAX
                unless corked
                  cork_socket socket
                  corked = true
                end
                fast_write_str socket, io_buffer.read_and_reset
              end
            end
          else
            body.each do |part|
              next if (byte_size = part.bytesize).zero?
              io_buffer.append byte_size.to_s(16), LINE_END, part, LINE_END
              if io_buffer.length > IO_BUFFER_LEN_MAX
                unless corked
                  cork_socket socket
                  corked = true
                end
                fast_write_str socket, io_buffer.read_and_reset
              end
            end
          end
          io_buffer.write CLOSE_CHUNKED
        elsif HAS_C_RESPONSE_HELPERS && body.instance_of?(::Array) && io_buffer.instance_of?(::Puma::IOBuffer)
          idx = 0
          len = body.length
          while idx < len
            res = io_buffer.write_array(body, idx, IO_BUFFER_LEN_MAX)
            break if res == true
            if res
              idx = res
              if io_buffer.length > IO_BUFFER_LEN_MAX
                unless corked
                  cork_socket socket
                  corked = true
                end
                fast_write_str socket, io_buffer.read_and_reset
              end
            else
              while idx < len
                part = body[idx]
                idx += 1
                next if part.bytesize.zero?
                io_buffer.write part
                if io_buffer.length > IO_BUFFER_LEN_MAX
                  unless corked
                    cork_socket socket
                    corked = true
                  end
                  fast_write_str socket, io_buffer.read_and_reset
                end
              end
              break
            end
          end
        else
          body.each do |part|
            next if part.bytesize.zero?
            io_buffer.write part
            if io_buffer.length > IO_BUFFER_LEN_MAX
              unless corked
                cork_socket socket
                corked = true
              end
              fast_write_str socket, io_buffer.read_and_reset
            end
          end
        end
        # may write last body part for non-chunked, also headers if array is empty
        unless io_buffer.empty?
          if !corked && HAS_C_FLUSH_SOCKET && io_buffer.instance_of?(::Puma::IOBuffer) &&
              (socket.instance_of?(::TCPSocket) || (HAS_UNIX_SOCKET && socket.instance_of?(::UNIXSocket)))
            return if flush_response_buffer(socket, io_buffer)
          end
          fast_write_str(socket, io_buffer.read_and_reset) unless io_buffer.empty?
        end
      else
        # for enum bodies
        cork_socket socket
        corked = true
        if chunked
          empty_body = true
          if HAS_C_RESPONSE_HELPERS && io_buffer.instance_of?(::Puma::IOBuffer)
            if HAS_C_FLUSH_SOCKET &&
                (socket.instance_of?(::TCPSocket) || (HAS_UNIX_SOCKET && socket.instance_of?(::UNIXSocket)))
              body.each do |part|
                next if part.nil? || (byte_size = part.bytesize).zero?
                empty_body = false
                if byte_size < BODY_LEN_MAX
                  io_buffer.write_chunked(part)
                  unless flush_response_buffer(socket, io_buffer)
                    fast_write_str socket, io_buffer.read_and_reset
                  end
                else
                  fast_write_str socket, io_buffer.read_chunked_and_reset(part)
                end
              end
            else
              body.each do |part|
                next unless (chunk = io_buffer.read_chunked_and_reset(part))
                empty_body = false
                fast_write_str socket, chunk
              end
            end
          else
            body.each do |part|
              next if part.nil? || (byte_size = part.bytesize).zero?
              empty_body = false
              io_buffer.append byte_size.to_s(16), LINE_END, part, LINE_END
              fast_write_str socket, io_buffer.read_and_reset
            end
          end
          if empty_body
            io_buffer << CLOSE_CHUNKED
            fast_write_str socket, io_buffer.read_and_reset
          else
            fast_write_str socket, CLOSE_CHUNKED
          end
        else
          fast_write_str socket, io_buffer.read_and_reset
          body.each do |part|
            next if part.bytesize.zero?
            fast_write_str socket, part
          end
        end
      end
      socket.flush unless socket.instance_of?(::TCPSocket)
      uncork_socket socket if corked
    rescue Errno::EAGAIN, Errno::EWOULDBLOCK
      raise ConnectionError, SOCKET_WRITE_ERR_MSG
    rescue Errno::EPIPE, SystemCallError, IOError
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

        if vs.respond_to?(:to_s) && !vs.to_s.empty?
          vs.to_s.split(NEWLINE).each do |v|
            next if illegal_header_value?(v)
            eh_str << "#{k}: #{v}\r\n"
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
      return false if conn == KEEP_ALIVE || conn == "Keep-Alive"
      return true if conn == CLOSE || conn == "Close"

      conn_down = conn.downcase
      conn_down.include?(CLOSE) && conn_down.split(",").any? { |option| option.strip == CLOSE }
    end
    private :request_has_close?

    # Ruby fallback for writing response status line and headers into io_buffer.
    # Returns nil when none of content-length, transfer-encoding, or rack.hijack
    # appeared in headers (zero allocation in the common case), otherwise returns
    # [content_length, has_transfer_encoding, response_hijack].
    def write_headers_ruby(status, headers, io_buffer, http_11)
      line_ending = LINE_END
      colon = COLON

      if status == 200
        io_buffer << (http_11 ? HTTP_11_200 : HTTP_10_200)
      else
        io_buffer.append(
          http_11 ? HTTP_11_PREFIX : HTTP_10_PREFIX,
          status.to_s, " ", fetch_status_code(status), line_ending
        )
      end

      content_length = nil
      has_transfer_encoding = false
      response_hijack = nil
      has_date = false

      headers.each do |k, vs|
        next if illegal_header_key?(k)

        key = k.downcase
        case key
        when CONTENT_LENGTH2
          next if illegal_header_value?(vs)
          # nil.to_i is 0, nil&.to_i is nil
          content_length = vs&.to_i
          next
        when TRANSFER_ENCODING
          content_length = nil
          has_transfer_encoding = true
        when HIJACK
          response_hijack = vs
          next
        when DATE
          has_date = true
        else
          next if key == "status" || key.start_with?("rack.")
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

      # RFC 9110 §6.6.1: an origin server with a clock MUST send a Date header
      # in 2xx/3xx/4xx responses and MUST NOT send one in 1xx responses
      io_buffer << cached_date_header if @date_header && !has_date && status >= 200

      if content_length || has_transfer_encoding || response_hijack
        [content_length, has_transfer_encoding, response_hijack]
      end
    end
    private :write_headers_ruby

    def cached_date_header
      sec = Process.clock_gettime(Process::CLOCK_REALTIME, :second)
      thread = Thread.current
      if thread.puma_date_sec == sec
        thread.puma_date_header
      else
        header = -"date: #{Time.at(sec).utc.httpdate}\r\n"
        thread.puma_date_sec = sec
        thread.puma_date_header = header
      end
    end
    private :cached_date_header
  end
end
