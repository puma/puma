# frozen_string_literal: true

require_relative 'detect'
require_relative 'client_env'
require_relative 'http_parser_error'
require_relative 'null_io'
require 'stringio'
require 'tempfile'

module Puma

  class ConnectionError < RuntimeError; end

  class HttpParserError501 < IOError; end

  # Raised when a +continue_callback+ answers an <tt>Expect: 100-continue</tt>
  # request itself, so the request body is never read.
  class ContinueRejected < StandardError
    attr_reader :response

    def initialize(response)
      super("Expect: 100-continue answered by continue_callback")
      @response = response
    end
  end

  #———————————————————————— DO NOT USE — this class is for internal use only ———


  # An instance of this class wraps a connection/socket.
  # For example, this could be an http request from a browser or from CURL.
  #
  # An instance of `Puma::Client` can be used as if it were an IO object
  # by the reactor. The reactor is expected to call `#to_io`
  # on any non-IO objects it polls. For example, nio4r internally calls
  # `IO::try_convert` (which may call `#to_io`) when a new socket is
  # registered.
  #
  # Instances of this class are responsible for knowing if the request line,
  # headers and body are fully buffered and verified via the `try_to_finish` method.
  # All verification of each request is done in the `Client` object.
  # They can be used to "time out" a response via the `timeout_at` reader.
  #
  # Most of the code for env processing and verification is contained
  # in `Puma::ClientEnv`, which is included.
  #
  class Client # :nodoc:

    include ClientEnv

    COMPRESSION_TRANSFER_CODINGS = %w[compress deflate gzip].freeze

    # chunked body validation (RFC 9112 §7.1, §7.1.1)
    CHUNK_SIZE_VALID = /\A0*\h{1,15}\z/.freeze
    CHUNK_EXT_TCHAR = /[!#$%&'*+\-.^_`|~0-9A-Za-z]/.freeze
    CHUNK_EXT_TOKEN = /#{CHUNK_EXT_TCHAR}+/.freeze
    CHUNK_EXT_QUOTED = /"(?:[\t \x21\x23-\x5B\x5D-\x7E\x80-\xFF]|\\[\t \x21-\x7E\x80-\xFF])*"/n.freeze
    CHUNK_EXT_VALID = /\A(?:[ \t]*;[ \t]*#{CHUNK_EXT_TOKEN}(?:[ \t]*=[ \t]*(?:#{CHUNK_EXT_TOKEN}|#{CHUNK_EXT_QUOTED}))?)+\z/n.freeze
    TRANSFER_CODING_VALID = /\A#{CHUNK_EXT_TOKEN}(?:[ \t]*;[ \t]*#{CHUNK_EXT_TOKEN}[ \t]*=[ \t]*(?:#{CHUNK_EXT_TOKEN}|#{CHUNK_EXT_QUOTED}))*\z/n.freeze
    TRAILER_FIELD_LINE = /\A#{CHUNK_EXT_TOKEN}:[\t \x21-\x7E\x80-\xFF]*\z/n.freeze
    CHUNK_VALID_ENDING = Const::LINE_END
    CHUNK_VALID_ENDING_SIZE = CHUNK_VALID_ENDING.bytesize
    BARE_LF = /(?<!\r)\n/.freeze
    HEX_DIGIT = Array.new(256) { |b| b.chr.match?(/\A\h\z/) ? b.chr.to_i(16) : nil }.freeze
    ONE_BYTE_CHUNK_RUN = /\G(?:1\r\n.\r\n)+/mn.freeze
    ONE_BYTE_CHUNK_DEL = "1\r\n".b.freeze
    private_constant :CHUNK_EXT_TCHAR, :CHUNK_EXT_TOKEN, :CHUNK_EXT_QUOTED, :CHUNK_EXT_VALID,
                     :TRAILER_FIELD_LINE, :TRANSFER_CODING_VALID, :BARE_LF,
                     :HEX_DIGIT, :ONE_BYTE_CHUNK_RUN, :ONE_BYTE_CHUNK_DEL

    # The maximum number of bytes we'll buffer looking for a valid
    # chunk header, and the maximum size of a trailer section.
    MAX_CHUNK_HEADER_SIZE = 4096

    SHUTDOWN_READ_GRACE = 1

    EAGER_READ_LIMIT = 4

    # The maximum amount of excess data the client sends
    # using chunk size extensions before we abort the connection.
    MAX_CHUNK_EXCESS = 16 * 1024

    # Content-Length header value validation
    CONTENT_LENGTH_VALUE_INVALID = /[^\d]/.freeze

    TE_ERR_MSG = 'Invalid Transfer-Encoding'

    # The object used for a request with no body. All requests with
    # no body share this one object since it has no state.
    EmptyBody = NullIO.new
    DeprecatedEmptyBody = DeprecatedNullIO.new

    attr_reader :env, :to_io, :body, :io, :timeout_at, :ready, :hijacked,
                :tempfile, :http_content_length_limit_exceeded,
                :requests_served, :error_status_code, :bytes_read

    attr_writer :peerip, :http_content_length_limit, :supported_http_methods,
                :allow_underscore_headers, :continue_callback, :unix_socket

    attr_accessor :remote_addr_header, :listener, :env_set_http_version,
                  :reactor_error, :empty_rack_input

    def initialize(io, env=nil, http_parser: nil)
      @io = io
      @to_io = io.to_io
      @proto_env = env
      @env = env&.dup

      http_parser ||= Puma.default_http_parser
      @parser = http_parser.respond_to?(:call) ? http_parser.call : http_parser.new
      @parsed_bytes = 0
      @read_header = true
      @read_proxy = false
      @ready = false

      @body = nil
      @empty_rack_input = EmptyBody
      @body_read_start = nil
      @buffer = nil
      @tempfile = nil

      @timeout_at = nil
      @header_deadline = nil

      @requests_served = 0
      @hijacked = false

      @http_content_length_limit = nil
      @http_content_length_limit_exceeded = nil
      @allow_underscore_headers = true
      @continue_callback = nil
      @error_status_code = nil
      @reactor_error = nil

      @peerip = nil
      @peer_family = nil
      @listener = nil
      @unix_socket = false
      @remote_addr_header = nil
      @expect_proxy_proto = false

      @body_remain = 0
      @bytes_read = 0
      @pending_write = nil

      @in_last_chunk = false

      # need unfrozen ASCII-8BIT, +'' is UTF-8
      @read_buffer = String.new # rubocop: disable Performance/UnfreezeString
    end

    def closed?
      @to_io.closed?
    end

    # Test to see if io meets a bare minimum of functioning, @to_io needs to be
    # used for MiniSSL::Socket
    def io_ok?
      @to_io.is_a?(::BasicSocket) && !closed?
    end

    # @!attribute [r] inspect
    def inspect
      "#<Puma::Client:0x#{object_id.to_s(16)} @ready=#{@ready.inspect}>"
    end

    # For the full hijack protocol, `env['rack.hijack']` is set to
    # `client.method :full_hijack`
    def full_hijack
      @hijacked = true
      env[HIJACK_IO] ||= @io
    end

    # @!attribute [r] in_data_phase
    def in_data_phase
      !(@read_header || @read_proxy)
    end

    def set_timeout(val)
      @timeout_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + val
    end

    def set_read_timeout(val)
      set_timeout(val)
      return if in_data_phase

      @header_deadline ||= @timeout_at
      @timeout_at = @header_deadline
    end

    # Number of seconds until the timeout elapses.
    # @!attribute [r] timeout
    def timeout
      [@timeout_at - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max
    end

    def reset
      @parser.reset
      @read_header = true
      @read_proxy = !!@expect_proxy_proto && @requests_served.zero?
      @env = @proto_env.dup
      @parsed_bytes = 0
      @ready = false
      @body_remain = 0
      @peerip = nil if @remote_addr_header
      @in_last_chunk = false
      @http_content_length_limit_exceeded = nil
      @error_status_code = nil
      @header_deadline = nil
    end

    # only used with back-to-back requests contained in the buffer
    def process_back_to_back_requests
      if @buffer
        return false unless try_to_parse_proxy_protocol

        @parsed_bytes = parser_execute

        @parser.finished? ? process_env_body : false
      end
    end

    # if a client sends back-to-back requests, the buffer may contain one or more
    # of them.
    def has_back_to_back_requests?
      !(@buffer.nil? || @buffer.empty?)
    end

    def close
      tempfile_close
      begin
        @io.close
      rescue IOError, Errno::EBADF
      end
    end

    def tempfile_close
      tf_path = @tempfile&.path
      @tempfile&.close
      File.unlink(tf_path) if tf_path
      @tempfile = nil
      @body = nil
    rescue Errno::ENOENT, IOError
    end

    # If necessary, read the PROXY protocol from the buffer. Returns
    # false if more data is needed.
    def try_to_parse_proxy_protocol
      if @read_proxy
        if @expect_proxy_proto == :v1
          crlf_index = @buffer.index "\r\n"

          unless crlf_index
            if "PROXY ".start_with? @buffer
              return false
            elsif @buffer.start_with? "PROXY "
              if @buffer.bytesize >= PROXY_PROTOCOL_V1_MAX_LENGTH
                raise ConnectionError, "PROXY protocol v1 line is too long"
              end
              return false
            end

            @read_proxy = false
            return true
          end

          if @buffer.start_with?("PROXY ") && crlf_index + 2 > PROXY_PROTOCOL_V1_MAX_LENGTH
            raise ConnectionError, "PROXY protocol v1 line is too long"
          end

          if md = PROXY_PROTOCOL_V1_REGEX.match(@buffer)
            if md[1]
              @peerip = md[1].split(" ")[0]
            end
            @buffer = md.post_match
          end
          # if the buffer has a \r\n but doesn't have a PROXY protocol
          # request, this is just HTTP from a non-PROXY client; move on
          @read_proxy = false
          return @buffer.size > 0
        end
      end
      true
    end

    def try_to_finish(&deadline)
      return false unless flush_pending_write
      return read_body(&deadline) if in_data_phase

      data = nil
      begin
        data = @io.read_nonblock(CHUNK_SIZE)
      rescue IO::WaitReadable
        return false
      rescue EOFError
        # Swallow error, don't log
      rescue SystemCallError, IOError
        raise ConnectionError, "Connection error detected during read"
      end

      # No data means a closed socket
      unless data
        @buffer = nil
        set_ready
        raise EOFError
      end

      @bytes_read += data.bytesize
      if @buffer
        @buffer << data
      else
        @buffer = data
      end

      return false unless try_to_parse_proxy_protocol

      @parsed_bytes = parser_execute

      @parser.finished? ? process_env_body : false
    end

    def eagerly_finish(&deadline)
      return true if @ready
      EAGER_READ_LIMIT.times do
        break unless !write_pending? && @to_io.wait_readable(0)
        read = @bytes_read
        return true if try_to_finish(&deadline)
        check_deadline(&deadline) if deadline
        return false if @bytes_read == read
      end
      false
    end

    def finish(timeout, &deadline)
      return if @ready
      set_read_timeout timeout
      read = @bytes_read
      until try_to_finish(&deadline)
        if @bytes_read > read
          set_read_timeout timeout
          read = @bytes_read
          timeout! if !in_data_phase && self.timeout == 0
        elsif self.timeout == 0
          timeout!
        end
        if deadline
          check_deadline(&deadline)
          limit = yield
          wait = [self.timeout, limit ? limit - Process.clock_gettime(Process::CLOCK_MONOTONIC) : 0.1].min
          wait_io(wait) if wait > 0
        else
          wait_io(self.timeout) || timeout!
        end
      end
    end

    def write_pending?
      !@pending_write.nil? || (@io.respond_to?(:write_pending?) && @io.write_pending?)
    end

    def take_pending_write
      str = @pending_write
      @pending_write = nil
      str
    end

    def wait_io(timeout)
      return @to_io.wait_readable(timeout) unless write_pending?
      @to_io.wait_writable(timeout)
    end
    private :wait_io

    # Wraps `@parser.execute` and adds meaningful error messages
    # @return [Integer] bytes of buffer read by parser
    #
    def parser_execute
      ret = @parser.execute(@env, @buffer, @parsed_bytes)

      if (proto = @env[SERVER_PROTOCOL]) && proto != HTTP_11 && !proto.start_with?('HTTP/1.')
        @error_status_code = 505
        @env[HTTP_CONNECTION] = CLOSE
        raise HttpParserError, "HTTP Version Not Supported: #{proto}"
      end

      if @env[REQUEST_METHOD] && @supported_http_methods != :any && !@supported_http_methods.key?(@env[REQUEST_METHOD])
        raise HttpParserError501, "#{@env[REQUEST_METHOD]} method is not supported"
      end
      ret
    rescue HttpParserError, HttpParserError501 => e
      @env[HTTP_CONNECTION] = 'close'
      if HttpParserError === e && e.message.start_with?('HTTP element REQUEST_URI', 'HTTP element REQUEST_PATH', 'HTTP element QUERY_STRING')
        @error_status_code = 414
        raise e
      end
      raise e unless HttpParserError === e && e.message.include?('non-SSL')

      req, _ = @buffer.split "\r\n\r\n"
      raise e if req.nil? || req.empty?

      request_line, headers = req.split "\r\n", 2

      # below checks for request issues and changes error message accordingly
      if !@env.key? REQUEST_METHOD
        if request_line.count(' ') != 2
           # maybe this is an SSL connection ?
          raise e
        else
          method = request_line[/\A[^ ]+/]
          raise e, "Invalid HTTP format, parsing fails. Bad method #{method}"
        end
      elsif !@env.key? REQUEST_PATH
        path = request_line[/\A[^ ]+ +([^ ?\r\n]+)/, 1]
        raise e, "Invalid HTTP format, parsing fails. Bad path #{path}"
      elsif request_line.match?(/\A[^ ]+ +[^ ?\r\n]+\?/) && !@env.key?(QUERY_STRING)
        query = request_line[/\A[^ ]+ +[^? ]+\?([^ ]+)/, 1]
        raise e, "Invalid HTTP format, parsing fails. Bad query #{query}"
      elsif !@env.key? SERVER_PROTOCOL
        # protocol is bad
        text = request_line.rpartition(' ').last
        raise HttpParserError, "Invalid HTTP format, parsing fails. Bad protocol #{text}"
      elsif headers && !headers.empty?
        # headers are bad
        hdrs = headers.split("\r\n").map { |h| h.gsub "\n", '\n'}.join "\n"
        raise HttpParserError, "Invalid HTTP format, parsing fails. Bad headers\n#{hdrs}"
      else
        raise e
      end
    end

    # processes the `env` and the request body
    def process_env_body
      validate_env
      ready = setup_body
      @env[RACK_INPUT] = @body unless @body.equal?(EmptyBody)
      raise HttpParserError if @error_status_code
      ready
    end

    def timeout!
      write_error(408) if in_data_phase
      raise ConnectionError
    end

    def write_error(status_code)
      begin
        write_interim ERROR_RESPONSE[status_code]
      rescue ConnectionError, MiniSSL::SSLError
      end
    end

    def write_interim(str)
      if @pending_write
        @pending_write << str
        return flush_pending_write
      end

      n = @io.write_nonblock(str, exception: false)
      if n == :wait_writable
        @pending_write = +str unless @io.respond_to?(:write_pending?) && @io.write_pending?
      elsif n < str.bytesize
        @pending_write = str.byteslice(n..-1)
      end
    rescue SystemCallError, IOError
      raise ConnectionError, "Connection error detected during write"
    end
    private :write_interim

    def flush_pending_write
      return true unless @pending_write

      n = @io.write_nonblock(@pending_write, exception: false)
      return false if n == :wait_writable

      @pending_write = n == @pending_write.bytesize ? nil : @pending_write.byteslice(n..-1)
      @pending_write.nil?
    rescue SystemCallError, IOError
      raise ConnectionError, "Connection error detected during write"
    end
    private :flush_pending_write

    def peerip
      return @peerip if @peerip

      if @remote_addr_header && (hdr = @env[@remote_addr_header]) && (addr = hdr[/[^\s,]+/])
        return @peerip = addr
      end

      @peerip ||= socket_peerip
    end

    def peer_family
      return @peer_family if @peer_family

      @peer_family ||= begin
                         @io.local_address.afamily
                       rescue IOError, SystemCallError, SocketError, NoMethodError
                         Socket::AF_INET
                       end
    end

    # Returns true if the persistent connection can be closed immediately
    # without waiting for the configured idle/shutdown timeout.
    # @version 5.0.0
    #
    def can_close?
      # Allow connection to close if we're not in the middle of parsing a request.
      @parsed_bytes == 0
    end

    def expect_proxy_proto=(val)
      if val
        if @read_header
          @read_proxy = true
        end
      else
        @read_proxy = false
      end
      @expect_proxy_proto = val
    end

    private

    IPV4_MAPPED_IPV6_PREFIX = "::ffff:"
    private_constant :IPV4_MAPPED_IPV6_PREFIX

    def socket_peerip
      return LOCALHOST_IPV4 if @unix_socket

      unmap_ipv6(@io.peeraddr.last)
    end

    # Converts IPv4-mapped IPv6 addresses (e.g. ::ffff:127.0.0.1) back to
    # their IPv4 form. These addresses appear when IPv4 clients connect to
    # a dual-stack IPv6 socket.
    def unmap_ipv6(addr)
      addr.delete_prefix(IPV4_MAPPED_IPV6_PREFIX)
    end

    # Checks the request `Transfer-Encoding` and/or `Content-Length` to see if
    # they are valid.  Raises errors if not, otherwise reads the body.
    # @return [Boolean] true if the body can be completely read, false otherwise
    #
    def setup_body
      # The parsers preserve underscores as commas to distinguish these aliases
      # from real framing headers. Reject them before 100 Continue or body reads,
      # regardless of allow_underscore_headers, to avoid proxy disagreements.
      if @env.key?('HTTP_CONTENT,LENGTH') || @env.key?('HTTP_TRANSFER,ENCODING')
        @error_status_code = 400
        @env[HTTP_CONNECTION] = CLOSE
        raise HttpParserError, 'Underscores are not allowed in HTTP framing headers'
      end

      @body_read_start = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond)

      te = @env[TRANSFER_ENCODING2]
      cl = @env[CONTENT_LENGTH]

      if te
        if @env[SERVER_PROTOCOL] == HTTP_10
          @error_status_code = 400
          @env[HTTP_CONNECTION] = CLOSE
          raise HttpParserError, "#{TE_ERR_MSG}, not allowed in HTTP/1.0"
        end
        if @env.key?(CONTENT_LENGTH)
          @error_status_code = 400
          @env[HTTP_CONNECTION] = CLOSE
          raise HttpParserError, "#{TE_ERR_MSG}, cannot be combined with Content-Length"
        end
        te_lwr = te.downcase
        if te.include? ','
          te_ary = te_lwr.split(',').map { |e| strip_ows(e) }
          te_ary.reject!(&:empty?)
        else
          te_ary = te_lwr.empty? ? [] : [te_lwr]
        end

        if te_ary.empty?
          @error_status_code = 400
          @env[HTTP_CONNECTION] = CLOSE
          raise HttpParserError, "#{TE_ERR_MSG}, empty value"
        end

        unless te_ary.all? { |coding| TRANSFER_CODING_VALID.match?(coding) }
          @error_status_code = 400
          @env[HTTP_CONNECTION] = CLOSE
          raise HttpParserError, "#{TE_ERR_MSG}, invalid syntax: '#{te}'"
        end

        if te_ary.length > 1
          if te_ary.count(CHUNKED) > 1
            raise HttpParserError, "#{TE_ERR_MSG}, multiple chunked: '#{te}'"
          elsif te_ary.last != CHUNKED
            raise HttpParserError, "#{TE_ERR_MSG}, last value must be chunked: '#{te}'"
          end
          raise HttpParserError501, "#{TE_ERR_MSG}, unsupported value: '#{te}'"
        elsif te_ary[0] != CHUNKED
          if COMPRESSION_TRANSFER_CODINGS.include? te_ary[0]
            raise HttpParserError   , "#{TE_ERR_MSG}, single value must be chunked: '#{te}'"
          else
            raise HttpParserError501, "#{TE_ERR_MSG}, unknown value: '#{te}'"
          end
        end
      elsif cl
        if CONTENT_LENGTH_VALUE_INVALID.match?(cl) || cl.empty?
          @error_status_code = 400
          @env[HTTP_CONNECTION] = 'close'
          raise HttpParserError, "Invalid Content-Length: #{cl.inspect}"
        end

        content_length = cl.to_i

        raise_above_http_content_limit if @http_content_length_limit&.< content_length
      end

      # Validate framing before req_env_post_parse rewrites underscore headers.
      # The callback sees the empty input until setup_body creates the real one.
      normalize_env
      req_env_post_parse

      if expect_continue?
        if @continue_callback && (response = @continue_callback.call(@env))
          reject_continue response
        end
        write_interim HTTP_11_100
      end

      @read_header = false

      parser_body = @parser.body

      if te
        @env.delete TRANSFER_ENCODING2
        return setup_chunked_body parser_body
      end

      @chunked_body = false

      unless cl
        @buffer = parser_body.empty? ? nil : parser_body
        @body = EmptyBody
        set_ready
        return true
      end

      remain = content_length - parser_body.bytesize

      if remain <= 0
        # Part of the parser_body is a pipelined request OR garbage. We'll deal with that later.
        if content_length == 0
          @body = EmptyBody
          if parser_body.empty?
            @buffer = nil
          else
            @buffer = parser_body
          end
        elsif remain == 0
          @body = StringIO.new parser_body
          @buffer = nil
        else
          @body = StringIO.new(parser_body[0,content_length])
          @buffer = parser_body[content_length..-1]
        end
        set_ready
        return true
      end

      if remain > MAX_BODY
        @body = Tempfile.create(Const::PUMA_TMP_BASE)
        File.unlink @body.path unless IS_WINDOWS
        @body.binmode
        @tempfile = @body
      else
        # The parser_body[0,0] trick is to get an empty string in the same
        # encoding as parser_body.
        @body = StringIO.new parser_body[0,0]
      end

      @body.write parser_body

      @body_remain = remain

      false
    end

    def read_body(&deadline)
      if @chunked_body
        return read_chunked_body(&deadline)
      end

      # Read an odd sized chunk so we can read even sized ones
      # after this
      remain = @body_remain

      # don't bother with reading zero bytes
      unless remain.zero?
        begin
          chunk = @io.read_nonblock(remain.clamp(0, CHUNK_SIZE), @read_buffer)
        rescue IO::WaitReadable
          return false
        rescue SystemCallError, IOError
          raise ConnectionError, "Connection error detected during read"
        end

        # No chunk means a closed socket
        unless chunk
          @body.close
          @buffer = nil
          set_ready
          raise EOFError
        end

        @bytes_read += chunk.bytesize
        if chunk.bytesize > remain
          pipelined = chunk.byteslice(remain..-1)
          chunk = chunk.byteslice(0, remain)
        end
        remain -= @body.write(chunk)
      end

      if remain <= 0
        @body.rewind
        @buffer = pipelined
        set_ready
        true
      else
        @body_remain = remain
        false
      end
    end

    def read_chunked_body(&deadline)
      begin
        chunk = @io.read_nonblock(CHUNK_SIZE, @read_buffer)
      rescue IO::WaitReadable
        return false
      rescue SystemCallError, IOError
        raise ConnectionError, "Connection error detected during read"
      end

      # No chunk means a closed socket
      unless chunk
        @body.close
        @buffer = nil
        set_ready
        raise EOFError
      end

      @bytes_read += chunk.bytesize
      if decode_chunk(chunk)
        @env[CONTENT_LENGTH] = @chunked_content_length.to_s
        return true
      end

      check_deadline(&deadline) if deadline
      false
    end

    def check_deadline
      limit = yield
      return unless limit

      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return if now < limit
      return if now < limit + SHUTDOWN_READ_GRACE && @to_io.wait_readable(0)

      timeout!
    end

    def setup_chunked_body(body)
      @chunked_body = true
      @partial_part_left = 0
      @prev_chunk = ""
      @excess_cr = 0
      @tempfile = nil
      @chunked_content_length = 0

      # The body[0,0] trick is to get an empty string in the same
      # encoding as body.
      @body = StringIO.new body[0,0]

      if decode_chunk(body)
        @env[CONTENT_LENGTH] = @chunked_content_length.to_s
        return true
      end
    end

    # @version 5.0.0
    def write_chunk(str)
      remain = @chunked_content_length + str.bytesize

      if @http_content_length_limit&.< remain
        raise_above_http_content_limit
      end

      # The length of a chunked body is unknown up front, so it starts in memory
      # and moves to a Tempfile once it grows past MAX_BODY, similar to Content-Length.
      if @tempfile.nil? && remain > MAX_BODY
        @tempfile = Tempfile.create(Const::PUMA_TMP_BASE)
        File.unlink @tempfile.path unless IS_WINDOWS
        @tempfile.binmode
        @tempfile.write @body.string
        @body = @tempfile
        @env[RACK_INPUT] = @body
      end

      @chunked_content_length += @body.write(str)
    end

    def flush_chunk_out(out)
      return if out.empty?
      @excess_cr -= out.bytesize
      write_chunk(out)
      out.clear
    end

    def decode_chunk(chunk)
      return finish_last_chunk(@prev_chunk + chunk) if @in_last_chunk

      buf = chunk.encoding == Encoding::ASCII_8BIT ? chunk : chunk.b
      size = buf.bytesize
      pos = 0

      if @partial_part_left > 0
        left = @partial_part_left
        cr = left - 2
        if (cr >= 0 && cr < size && buf.getbyte(cr) != 13) || (left <= size && buf.getbyte(left - 1) != 10)
          raise HttpParserError, "Chunk size mismatch"
        end
        if left <= size
          write_chunk(buf.byteslice(0, cr)) if cr > 0
          pos = left
          @partial_part_left = 0
        else
          write_chunk(left == size + 1 ? buf.byteslice(0, cr) : buf) if cr > 0
          @partial_part_left = left - size
          return false
        end
      end

      unless @prev_chunk.empty?
        buf = (@prev_chunk + (pos == 0 ? buf : buf.byteslice(pos, size - pos))).b
        @prev_chunk = ""
        size = buf.bytesize
        pos = 0
      end

      out = String.new # rubocop: disable Performance/UnfreezeString
      limit_left = @http_content_length_limit ? @http_content_length_limit - @chunked_content_length : nil

      while pos < size
        if buf.getbyte(pos) == 49 && buf.getbyte(pos + 1) == 13 &&
           buf.getbyte(pos + 6) == 49 && buf.getbyte(pos + 7) == 13 &&
           (m = ONE_BYTE_CHUNK_RUN.match(buf, pos))
          run_end = m.end(0)
          expected_len = (run_end - pos) / 6
          if limit_left
            raise_above_http_content_limit if expected_len > limit_left
            limit_left -= expected_len
          end
          decoded = buf.byteslice(pos, run_end - pos).delete(ONE_BYTE_CHUNK_DEL)
          if decoded.bytesize == expected_len
            if out.empty? && (run_end == size || expected_len >= 1024)
              @excess_cr -= expected_len
              write_chunk(decoded)
            else
              out << decoded
            end
          else
            p = pos + 3
            while p < run_end
              out << buf.getbyte(p)
              p += 6
            end
          end
          pos = run_end
          next
        end

        nl = buf.index("\n", pos)
        unless nl
          rem = size - pos
          raise HttpParserError, "maximum size of chunk header exceeded" if rem >= MAX_CHUNK_HEADER_SIZE
          @prev_chunk = buf.byteslice(pos, rem)
          break
        end

        hdr_end = nl - 1
        raise HttpParserError, "Invalid chunk header: bare LF" if hdr_end < pos || buf.getbyte(hdr_end) != 13
        raise HttpParserError, "maximum size of chunk header exceeded" if nl - pos + 1 > MAX_CHUNK_HEADER_SIZE

        i = pos
        i += 1 while i < hdr_end && buf.getbyte(i) == 48
        len = sig = 0
        while i < hdr_end && (d = HEX_DIGIT[buf.getbyte(i)])
          len = (len << 4) | d
          sig += 1
          i += 1
        end

        ext_len = 0
        unless i == hdr_end && hdr_end > pos && sig <= 15
          header = buf.byteslice(pos, hdr_end - pos)
          if (semi = header.index(';'))
            chunk_hex = rstrip_ows(header.byteslice(0, semi))
            chunk_ext = header.byteslice(semi, header.bytesize - semi)
            raise HttpParserError, "Invalid chunk extension" unless CHUNK_EXT_VALID.match?(chunk_ext)
            ext_len = header.bytesize - chunk_hex.bytesize
          else
            chunk_hex = header
          end
          unless CHUNK_SIZE_VALID.match?(chunk_hex)
            raise HttpParserError, chunk_hex.empty? ? "Chunk size cannot be empty or nil" : "Invalid chunk size: '#{chunk_hex}'"
          end
          len = chunk_hex.to_i(16)
        end

        data_start = nl + 1
        if len == 0
          flush_chunk_out(out)
          @in_last_chunk = true
          @body.rewind
          return finish_last_chunk(buf.byteslice(data_start, size - data_start))
        end

        if ext_len > 0
          flush_chunk_out(out)
          @excess_cr += ext_len - len
          raise HttpParserError, "Maximum chunk excess detected" if @excess_cr >= MAX_CHUNK_EXCESS
        end

        avail = size - data_start
        need = len + 2
        if avail >= need
          if buf.getbyte(data_start + len) != 13 || buf.getbyte(data_start + len + 1) != 10
            raise HttpParserError, "Chunk size mismatch"
          end
          if ext_len == 0 && len < 1024
            if limit_left
              raise_above_http_content_limit if len > limit_left
              limit_left -= len
            end
            case len
            when 1 then out << buf.getbyte(data_start)
            when 2 then out << buf.getbyte(data_start) << buf.getbyte(data_start + 1)
            else out << buf.byteslice(data_start, len)
            end
          else
            flush_chunk_out(out)
            @excess_cr -= len if ext_len == 0
            write_chunk(buf.byteslice(data_start, len))
            limit_left -= len if limit_left
          end
          pos = data_start + need
        else
          flush_chunk_out(out)
          @excess_cr -= len if ext_len == 0
          if avail == 0
            @partial_part_left = need
          elsif avail <= len
            write_chunk(buf.byteslice(data_start, avail))
            @partial_part_left = need - avail
          else
            raise HttpParserError, "Chunk size mismatch" if buf.getbyte(data_start + len) != 13
            write_chunk(buf.byteslice(data_start, len))
            @partial_part_left = 1
          end
          return false
        end
      end

      flush_chunk_out(out)
      false
    end

    # Consume the terminator that ends a chunked body. Per RFC 9112 §7.1.2
    # this is either a bare CRLF or an optional trailer section ending in
    # CRLF*2. Puma does not surface trailers, so we skip past them. Bytes
    # past the terminator belong to the next pipelined request.
    def finish_last_chunk(rest)
      rest = rest.b
      if rest.start_with?(CHUNK_VALID_ENDING)
        trailer_end = CHUNK_VALID_ENDING_SIZE
      elsif rest.start_with?("\n")
        @env[HTTP_CONNECTION] = CLOSE
        raise HttpParserError, "Invalid chunk trailer: bare LF"
      elsif idx = rest.index(CHUNK_VALID_ENDING * 2)
        trailer_end = idx + CHUNK_VALID_ENDING_SIZE * 2
        if trailer_end > MAX_CHUNK_HEADER_SIZE
          @env[HTTP_CONNECTION] = CLOSE
          raise HttpParserError, "maximum size of chunk trailer exceeded"
        end
        trailer_section = rest.byteslice(0, idx)
        if BARE_LF.match?(trailer_section)
          @env[HTTP_CONNECTION] = CLOSE
          raise HttpParserError, "Invalid chunk trailer: bare LF"
        end
        trailer_section.split(CHUNK_VALID_ENDING, -1).each do |line|
          unless TRAILER_FIELD_LINE.match?(line)
            @env[HTTP_CONNECTION] = CLOSE
            raise HttpParserError, "Invalid chunk trailer"
          end
        end
      elsif BARE_LF.match?(rest)
        @env[HTTP_CONNECTION] = CLOSE
        raise HttpParserError, "Invalid chunk trailer: bare LF"
      elsif rest.bytesize < MAX_CHUNK_HEADER_SIZE
        @prev_chunk = rest
        return false
      end

      if trailer_end.nil? || trailer_end > MAX_CHUNK_HEADER_SIZE
        @env[HTTP_CONNECTION] = CLOSE
        raise HttpParserError, "maximum size of chunk trailer exceeded"
      end

      @prev_chunk = ""
      @buffer = rest[trailer_end..-1]
      @buffer = nil if @buffer.empty?
      set_ready
      true
    end

    def set_ready
      if @body_read_start
        @env['puma.request_body_wait'] = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond) - @body_read_start
      end
      @requests_served += 1
      @ready = true
    end

    # RFC 9110 §10.1.1: Expect is a comma-separated list of expectations,
    # 100-continue is matched case-insensitively, empty elements are ignored
    # (RFC 9110 §5.6.1.2), and HTTP/1.0 requests must ignore it.
    def expect_continue?
      expect = @env[HTTP_EXPECT]
      return false unless expect && @env[SERVER_PROTOCOL] != HTTP_10
      return true if expect.casecmp?(CONTINUE)

      expect.split(',').any? { |e| strip_ows(e).casecmp?(CONTINUE) }
    end

    # See:
    # https://httpwg.org/specs/rfc9110.html#rfc.section.5.6.1.1
    # https://httpwg.org/specs/rfc9112.html#rfc.section.6.1
    def strip_ows(str)
      str = rstrip_ows(str)
      start = 0
      start += 1 while ows?(str.getbyte(start))
      str.byteslice(start, str.bytesize - start)
    end

    def rstrip_ows(str)
      len = str.bytesize
      len -= 1 while len > 0 && ows?(str.getbyte(len - 1))
      str.byteslice(0, len)
    end

    def ows?(byte)
      byte == 0x20 || byte == 0x09
    end

    def reject_continue(response)
      @buffer = nil
      @body = EmptyBody
      @env[HTTP_CONNECTION] = 'close'
      raise ContinueRejected, response
    end

    def raise_above_http_content_limit
      @http_content_length_limit_exceeded = true
      @buffer = nil
      @body = EmptyBody
      @error_status_code = 413
      @env[HTTP_CONNECTION] = 'close'
      raise HttpParserError, "Payload Too Large"
    end
  end
end
