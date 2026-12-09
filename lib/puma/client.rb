# frozen_string_literal: true

require_relative 'detect'
require_relative 'io_buffer'
require_relative 'client_env'
require_relative 'http_parser_error'
require_relative 'null_io'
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

    # this tests all values but the last, which must be chunked
    ALLOWED_TRANSFER_ENCODING = %w[compress deflate gzip].freeze

    # chunked body validation (RFC 9112 §7.1, §7.1.1)
    CHUNK_SIZE_VALID = /\A\h+\z/.freeze
    CHUNK_EXT_TCHAR = /[!#$%&'*+\-.^_`|~0-9A-Za-z]/.freeze
    CHUNK_EXT_TOKEN = /#{CHUNK_EXT_TCHAR}+/.freeze
    CHUNK_EXT_QUOTED = /"(?:[\t \x21\x23-\x5B\x5D-\x7E\x80-\xFF]|\\[\t \x21-\x7E\x80-\xFF])*"/n.freeze
    CHUNK_EXT_VALID = /\A(?:[ \t]*;[ \t]*#{CHUNK_EXT_TOKEN}(?:[ \t]*=[ \t]*(?:#{CHUNK_EXT_TOKEN}|#{CHUNK_EXT_QUOTED}))?)+\z/n.freeze
    TRANSFER_CODING_VALID = /\A#{CHUNK_EXT_TOKEN}(?:[ \t]*;[ \t]*#{CHUNK_EXT_TOKEN}[ \t]*=[ \t]*(?:#{CHUNK_EXT_TOKEN}|#{CHUNK_EXT_QUOTED}))*\z/n.freeze
    TRAILER_FIELD_LINE = /\A#{CHUNK_EXT_TOKEN}:[\t \x21-\x7E\x80-\xFF]*\z/n.freeze
    CHUNK_VALID_ENDING = Const::LINE_END
    CHUNK_VALID_ENDING_SIZE = CHUNK_VALID_ENDING.bytesize
    CHUNK_TRAILER_END = "\r\n\r\n"
    EMPTY_BINARY = "".b.freeze
    BARE_LF = /(?<!\r)\n/.freeze
    private_constant :CHUNK_EXT_TCHAR, :CHUNK_EXT_TOKEN, :CHUNK_EXT_QUOTED, :CHUNK_EXT_VALID,
                     :TRAILER_FIELD_LINE, :TRANSFER_CODING_VALID, :BARE_LF,
                     :CHUNK_TRAILER_END, :EMPTY_BINARY

    # The maximum number of bytes we'll buffer looking for a valid
    # chunk header, and the maximum size of a trailer section.
    MAX_CHUNK_HEADER_SIZE = 4096

    SHUTDOWN_READ_GRACE = 1

    # The maximum amount of excess data the client sends
    # using chunk size extensions before we abort the connection.
    MAX_CHUNK_EXCESS = 16 * 1024

    # Content-Length header value validation
    CONTENT_LENGTH_VALUE_INVALID = /[^\d]/.freeze

    TE_ERR_MSG = 'Invalid Transfer-Encoding'

    # See:
    # https://httpwg.org/specs/rfc9110.html#rfc.section.5.6.1.1
    # https://httpwg.org/specs/rfc9112.html#rfc.section.6.1
    STRIP_OWS = /\A[ \t]+|[ \t]+\z/

    # The object used for a request with no body. All requests with
    # no body share this one object since it has no state.
    EmptyBody = NullIO.new

    HAS_NATIVE_PARSER = defined?(Puma::HttpParser)
    HAS_C_DUP_ENV = HAS_NATIVE_PARSER && Puma::HttpParser.respond_to?(:dup_env)
    HAS_C_PEERIP = HAS_NATIVE_PARSER && Puma::HttpParser.respond_to?(:peerip)
    HAS_C_READ_AND_PARSE = HAS_NATIVE_PARSER && Puma::HttpParser.method_defined?(:read_and_parse)
    HAS_C_IO_BUFFER = defined?(Puma::IOBuffer) && Puma::IOBuffer.method_defined?(:write_response_headers)
    HAS_C_FLUSH_SOCKET = defined?(Puma::IOBuffer) && Puma::IOBuffer.method_defined?(:flush_to_socket)
    private_constant :HAS_NATIVE_PARSER, :HAS_C_DUP_ENV, :HAS_C_PEERIP, :HAS_C_READ_AND_PARSE, :HAS_C_IO_BUFFER, :HAS_C_FLUSH_SOCKET

    class ConnectionClosed # :nodoc:
      def initialize(server, io)
        @server = server
        @io = io
      end

      def call
        @server.closed_socket?(@io)
      end

      def to_proc
        -> { @server.closed_socket?(@io) }
      end
    end
    private_constant :ConnectionClosed

    attr_reader :env, :to_io, :body, :io, :timeout_at, :ready, :hijacked,
                :tempfile, :io_buffer, :http_content_length_limit_exceeded,
                :requests_served, :error_status_code, :bytes_read,
                :plain_socket, :native_parser, :parser_flags, :has_parser_flags,
                :c_io_buffer, :c_flush_socket, :pending_write

    attr_writer :peerip, :http_content_length_limit, :supported_http_methods,
                :allow_underscore_headers, :continue_callback

    attr_accessor :remote_addr_header, :listener, :env_set_http_version,
                  :reactor_error, :empty_rack_input

    def initialize(io, env=nil, parser=nil, io_buf=nil, http_parser: nil, io_buffer: nil)
      @io = io
      @to_io = io.to_io
      @io_buffer = io_buf || io_buffer || IOBuffer.new
      is_c_buf = @io_buffer.instance_of?(Puma::IOBuffer)
      @c_io_buffer = HAS_C_IO_BUFFER && is_c_buf
      @c_flush_socket = HAS_C_FLUSH_SOCKET && is_c_buf
      @proto_env = env
      @env = if env
        HAS_C_DUP_ENV ? Puma::HttpParser.dup_env(env) : env.dup
      end

      parser ||= http_parser
      if HAS_NATIVE_PARSER && parser.instance_of?(Puma::HttpParser)
        @parser = parser
        @native_parser = HAS_C_READ_AND_PARSE
      else
        parser ||= Puma.default_http_parser
        @parser = parser.respond_to?(:call) ? parser.call : parser.new
        @native_parser = HAS_C_READ_AND_PARSE && @parser.instance_of?(Puma::HttpParser)
      end
      @plain_socket = @io.instance_of?(::TCPSocket) || (HAS_UNIX_SOCKET && @io.instance_of?(::UNIXSocket))
      @parsed_bytes = 0
      @parser_flags = 0
      @has_parser_flags = false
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
      @full_hijack_proc = self
      @connection_closed_proc = nil

      @http_content_length_limit = nil
      @http_content_length_limit_exceeded = nil
      @allow_underscore_headers = true
      @continue_callback = nil
      @error_status_code = nil
      @reactor_error = nil

      @peerip = nil
      @peer_family = nil
      @listener = nil
      @remote_addr_header = nil
      @expect_proxy_proto = false

      @body_remain = 0
      @bytes_read = 0
      @pending_write = nil

      @in_last_chunk = false

      # Lazily allocated unfrozen ASCII-8BIT buffer for Ruby fallback & body reads
      @read_buffer = nil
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

    # For the full hijack protocol, `env['rack.hijack']` responds to `#call`
    # by invoking `#full_hijack`.
    def full_hijack
      @hijacked = true
      env[HIJACK_IO] ||= @io
    end
    alias call full_hijack

    def to_proc
      -> { full_hijack }
    end

    def connection_closed_proc(server)
      @connection_closed_proc ||= ConnectionClosed.new(server, @io)
    end

    # Releases the underlying native `HttpParser` and `IOBuffer` for reuse in
    # Server's bounded pool once the connection has been closed.
    def release_reusable_resources
      return false if @hijacked || !HAS_NATIVE_PARSER
      return false unless @parser.instance_of?(Puma::HttpParser) && @io_buffer.instance_of?(Puma::IOBuffer)

      parser = @parser
      io_buffer = @io_buffer
      @parser = nil
      @io_buffer = nil
      parser.reset
      io_buffer.reset
      yield parser, io_buffer if block_given?
      true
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
    def timeout(now = Process.clock_gettime(Process::CLOCK_MONOTONIC))
      t = @timeout_at - now
      t > 0 ? t : 0
    end

    def reset
      @parser.reset
      @io_buffer.reset unless @io_buffer.empty?
      @read_header = true
      @read_proxy = !!@expect_proxy_proto && @requests_served.zero?
      @env = HAS_C_DUP_ENV ? Puma::HttpParser.dup_env(@proto_env) : @proto_env.dup
      @parsed_bytes = 0
      @parser_flags = 0
      @has_parser_flags = false
      @ready = false
      @body_remain = 0
      @body_read_start = nil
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

        if @parser.finished?
          load_parser_flags if @native_parser
          process_env_body
        else
          false
        end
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
      @body = nil
      return unless @tempfile

      tf_path = @tempfile.path
      @tempfile.close
      File.unlink(tf_path) if tf_path
      @tempfile = nil
    rescue Errno::ENOENT, IOError
      @tempfile = nil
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

    def try_to_finish
      return false unless flush_pending_write
      if in_data_phase
        return block_given? ? read_body { yield } : read_body
      end

      if @native_parser && @plain_socket && @buffer.nil? && !@read_proxy
        res = begin
          @parser.read_and_parse(@io, @env)
        rescue HttpParserError
          @env[HTTP_CONNECTION] = CLOSE
          raise
        end

        case res
        when true
          nread = @parser.nread
          @parsed_bytes = nread
          @bytes_read += nread + @parser.body.bytesize
          load_parser_flags
          validate_protocol_and_method
          return process_env_body
        when :wait_readable
          return false
        when :eof
          @buffer = nil
          set_ready
          raise EOFError
        when :conn_reset
          raise ConnectionError, "Connection error detected during read"
        when :parse_error
          @buffer = @parser.last_read_buffer
          @bytes_read += @buffer.bytesize if @buffer
          @parser.reset
          @parsed_bytes = 0
          if @proto_env
            @env = HAS_C_DUP_ENV ? Puma::HttpParser.dup_env(@proto_env) : @proto_env.dup
          else
            @env.clear
          end
          parser_execute
        when ::String
          @bytes_read += res.bytesize
          @buffer = res
          @parsed_bytes = @parser.nread
          @parsed_bytes = parser_execute if @parsed_bytes == 0
          if @parser.finished?
            load_parser_flags
            return process_env_body
          end
          return false
        end
        # :fallback falls through to Ruby read path
      end

      data = read_nonblock_header
      return false if data == :wait_readable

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

      unless try_to_parse_proxy_protocol
        @buffer = @buffer.dup if @buffer.equal?(@read_buffer)
        return false
      end

      @parsed_bytes = parser_execute

      if @parser.finished?
        load_parser_flags if @native_parser
        process_env_body
      else
        @buffer = @buffer.dup if @buffer.equal?(@read_buffer)
        false
      end
    end

    def eagerly_finish
      return true if @ready
      has_deadline = block_given?
      while !write_pending?
        read = @bytes_read
        if has_deadline
          return true if try_to_finish { yield }
          check_deadline { yield }
        else
          return true if try_to_finish
        end
        return false if @bytes_read == read
      end
      false
    end

    def finish(timeout)
      return if @ready
      set_read_timeout timeout
      read = @bytes_read
      has_deadline = block_given?
      until (has_deadline ? try_to_finish { yield } : try_to_finish)
        if @bytes_read > read
          set_read_timeout timeout
          read = @bytes_read
          timeout! if !in_data_phase && self.timeout == 0
        elsif self.timeout == 0
          timeout!
        end
        if has_deadline
          check_deadline { yield }
          limit = yield
          wait = [self.timeout, limit ? limit - Process.clock_gettime(Process::CLOCK_MONOTONIC) : 0.1].min
          wait_io(wait) if wait > 0
        else
          wait_io(self.timeout) || timeout!
        end
      end
    end

    def write_pending?
      return true unless @pending_write.nil?
      return false if @plain_socket

      @io.respond_to?(:write_pending?) && @io.write_pending?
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

    def load_parser_flags
      @parser_flags = @parser.flags
      @has_parser_flags = (@parser_flags & (FLAG_IS_HTTP_11 | FLAG_IS_HTTP_10)) != 0
    end
    private :load_parser_flags

    def validate_protocol_and_method
      unless @has_parser_flags
        if (proto = @env[SERVER_PROTOCOL]) && proto != HTTP_11 && !proto.start_with?('HTTP/1.')
          @error_status_code = 505
          @env[HTTP_CONNECTION] = CLOSE
          raise HttpParserError, "HTTP Version Not Supported: #{proto}"
        end
      end

      if @supported_http_methods != :any && (meth = @env[REQUEST_METHOD]) && !@supported_http_methods.key?(meth)
        @env[HTTP_CONNECTION] = CLOSE
        raise HttpParserError501, "#{meth} method is not supported"
      end
    end
    private :validate_protocol_and_method

    def read_nonblock_header
      buf = (@read_buffer ||= +EMPTY_BINARY)
      @io.read_nonblock(CHUNK_SIZE, buf, exception: false)
    rescue IO::WaitReadable
      :wait_readable
    rescue EOFError
      nil
    rescue SystemCallError, IOError
      raise ConnectionError, "Connection error detected during read"
    end
    private :read_nonblock_header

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

      if @supported_http_methods != :any && (meth = @env[REQUEST_METHOD]) && !@supported_http_methods.key?(meth)
        raise HttpParserError501, "#{meth} method is not supported"
      end
      ret
    rescue => e
      @env[HTTP_CONNECTION] = 'close'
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
        text = request_line[/[^ ]*\z/]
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
      temp = setup_body
      normalize_env
      req_env_post_parse
      raise HttpParserError if @error_status_code
      temp
    end

    def timeout!
      write_error(408) if in_data_phase
      raise ConnectionError
    end

    def write_error(status_code)
      begin
        write_interim ERROR_RESPONSE[status_code]
      rescue StandardError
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

      if @remote_addr_header
        hdr = (@env[@remote_addr_header] || socket_peerip).split(/[\s,]/).first
        @peerip = hdr
        return hdr
      end

      @peerip ||= socket_peerip
    end

    def peer_family
      return @peer_family if @peer_family

      @peer_family ||= begin
                         @io.local_address.afamily
                       rescue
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
      if HAS_C_PEERIP && @io.instance_of?(::TCPSocket)
        ip = Puma::HttpParser.peerip(@io)
        return ip if ip
      end
      unmap_ipv6(@io.peeraddr.last)
    end

    # Converts IPv4-mapped IPv6 addresses (e.g. ::ffff:127.0.0.1) back to
    # their IPv4 form. These addresses appear when IPv4 clients connect to
    # a dual-stack IPv6 socket.
    def unmap_ipv6(addr)
      addr.start_with?(IPV4_MAPPED_IPV6_PREFIX) ? addr.delete_prefix(IPV4_MAPPED_IPV6_PREFIX) : addr
    end

    # Checks the request `Transfer-Encoding` and/or `Content-Length` to see if
    # they are valid.  Raises errors if not, otherwise reads the body.
    # @return [Boolean] true if the body can be completely read, false otherwise
    #
    def setup_body
      flags = @has_parser_flags ? @parser_flags : -1

      # The parsers preserve underscores as commas to distinguish these aliases
      # from real framing headers. Reject them before 100 Continue or body reads,
      # regardless of allow_underscore_headers, to avoid proxy disagreements.
      if (flags < 0 || (flags & FLAG_HAS_UNDERSCORE) != 0) &&
          (@env.key?('HTTP_CONTENT,LENGTH') || @env.key?('HTTP_TRANSFER,ENCODING'))
        @error_status_code = 400
        @env[HTTP_CONNECTION] = CLOSE
        raise HttpParserError, 'Underscores are not allowed in HTTP framing headers'
      end

      te = flags < 0 || (flags & FLAG_HAS_TRANSFER_ENCODING) != 0 ? @env[TRANSFER_ENCODING2] : nil
      cl = flags < 0 || (flags & FLAG_HAS_CONTENT_LENGTH) != 0 ? @env[CONTENT_LENGTH] : nil

      if te
        if cl || @env.key?(CONTENT_LENGTH)
          @error_status_code = 400
          @env[HTTP_CONNECTION] = CLOSE
          raise HttpParserError, "#{TE_ERR_MSG}, cannot be combined with Content-Length"
        end
        unless te == CHUNKED || te.casecmp?(CHUNKED)
          te_lwr = te.downcase
          if te.include? ','
            te_ary = te_lwr.split(',').each { |e| e.gsub!(STRIP_OWS, "") }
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
            te_count = te_ary.count CHUNKED
            te_valid = te_ary[0..-2].all? { |e| ALLOWED_TRANSFER_ENCODING.include? e }
            if te_count > 1
              raise HttpParserError   , "#{TE_ERR_MSG}, multiple chunked: '#{te}'"
            elsif te_ary.last != CHUNKED
              raise HttpParserError   , "#{TE_ERR_MSG}, last value must be chunked: '#{te}'"
            elsif !te_valid
              raise HttpParserError501, "#{TE_ERR_MSG}, unknown value: '#{te}'"
            end
          elsif te_ary[0] != CHUNKED
            if ALLOWED_TRANSFER_ENCODING.include? te_ary[0]
              raise HttpParserError   , "#{TE_ERR_MSG}, single value must be chunked: '#{te}'"
            else
              raise HttpParserError501, "#{TE_ERR_MSG}, unknown value: '#{te}'"
            end
          end
        end
      elsif cl && (CONTENT_LENGTH_VALUE_INVALID.match?(cl) || cl.empty?)
        @error_status_code = 400
        @env[HTTP_CONNECTION] = 'close'
        raise HttpParserError, "Invalid Content-Length: #{cl.inspect}"
      end

      if (flags < 0 || (flags & FLAG_HAS_EXPECT) != 0) &&
          @env[HTTP_EXPECT] == CONTINUE &&
          (flags < 0 ? @env[SERVER_PROTOCOL] != HTTP_10 : (flags & FLAG_IS_HTTP_10) == 0)
        if @continue_callback
          response = @continue_callback.call(@env)
          # The callback can change the env before normalization.
          @has_parser_flags = false
          reject_continue response if response
        end
        write_interim HTTP_11_100
      end

      @read_header = false

      parser_body = @parser.body

      if te
        @body_read_start = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond)
        @env.delete TRANSFER_ENCODING2
        @buffer = nil
        return setup_chunked_body parser_body
      end

      @chunked_body = false

      unless cl
        @buffer = parser_body.empty? ? nil : parser_body
        @body = EmptyBody
        @env[REQUEST_BODY_WAIT] = ZERO_FLOAT
        set_ready
        return true
      end

      content_length = cl.to_i

      raise_above_http_content_limit if @http_content_length_limit&.< content_length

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
          @body = StringIO.new(parser_body.byteslice(0, content_length))
          @buffer = parser_body.byteslice(content_length..-1)
        end
        @env[REQUEST_BODY_WAIT] = ZERO_FLOAT
        set_ready
        return true
      end

      @body_read_start = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond)
      @buffer = nil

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

    def read_body
      if @chunked_body
        return block_given? ? read_chunked_body { yield } : read_chunked_body
      end

      # Read an odd sized chunk so we can read even sized ones
      # after this
      remain = @body_remain

      # don't bother with reading zero bytes
      unless remain.zero?
        buf = (@read_buffer ||= +EMPTY_BINARY)
        begin
          chunk = @io.read_nonblock(remain.clamp(0, CHUNK_SIZE), buf, exception: false)
          return false if chunk == :wait_readable
        rescue IO::WaitReadable
          return false
        rescue EOFError
          chunk = nil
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
        remain -= @body.write(chunk)
      end

      if remain <= 0
        @body.rewind
        @buffer = nil
        set_ready
        true
      else
        @body_remain = remain
        false
      end
    end

    def read_chunked_body
      buf = (@read_buffer ||= +EMPTY_BINARY)
      has_deadline = block_given?
      while true
        begin
          chunk = @io.read_nonblock(CHUNK_SIZE, buf, exception: false)
          return false if chunk == :wait_readable
        rescue IO::WaitReadable
          return false
        rescue EOFError
          chunk = nil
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

        check_deadline { yield } if has_deadline
      end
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

    def check_chunk_ending(str, left)
      (left - CHUNK_VALID_ENDING_SIZE...left).each do |i|
        next if i < 0 || i >= str.bytesize

        unless str.getbyte(i) == CHUNK_VALID_ENDING.getbyte(i - left + CHUNK_VALID_ENDING_SIZE)
          raise HttpParserError, "Chunk size mismatch"
        end
      end
    end

    def decode_chunk(chunk)
      return finish_last_chunk(@prev_chunk.empty? ? chunk : @prev_chunk + chunk) if @in_last_chunk

      chunk = chunk.b unless chunk.encoding == Encoding::BINARY

      if @partial_part_left > 0
        check_chunk_ending(chunk, @partial_part_left)
        chunk_size = chunk.bytesize
        if @partial_part_left <= chunk_size
          if @partial_part_left > 2
            write_chunk(chunk.byteslice(0, @partial_part_left - 2)) # skip the \r\n
          end
          pos = @partial_part_left
          @partial_part_left = 0
        else
          if @partial_part_left > 2
            if @partial_part_left == chunk_size + 1
              # Don't include the last \r
              write_chunk(chunk.byteslice(0, @partial_part_left - 2))
            else
              # don't include the last \r\n
              write_chunk(chunk)
            end
          end
          @partial_part_left -= chunk_size
          return false
        end
      else
        pos = 0
      end

      if @prev_chunk.empty?
        buf = chunk
      else
        buf = @prev_chunk.b + chunk
        @prev_chunk = ""
        pos = 0
      end
      buf_size = buf.bytesize

      while pos < buf_size
        lf = buf.index("\n", pos)
        unless lf
          rem = buf_size - pos
          if @prev_chunk.bytesize + rem >= MAX_CHUNK_HEADER_SIZE
            raise HttpParserError, "maximum size of chunk header exceeded"
          end

          @prev_chunk = buf.byteslice(pos, rem)
          return false
        end

        if lf == pos || buf.getbyte(lf - 1) != 13
          raise HttpParserError, "Invalid chunk header: bare LF"
        end

        header_end = lf - 1
        header_len = header_end - pos
        line_len = lf - pos + 1

        # Fast path: pure ASCII hex digits with no chunk extension
        len = 0
        hex_ok = header_len > 0
        i = pos
        while i < header_end
          b = buf.getbyte(i)
          if b >= 48 && b <= 57
            len = (len << 4) | (b - 48)
          elsif b >= 97 && b <= 102
            len = (len << 4) | (b - 87)
          elsif b >= 65 && b <= 70
            len = (len << 4) | (b - 55)
          else
            hex_ok = false
            break
          end
          i += 1
        end

        if hex_ok
          chunk_hex_len = header_len
        else
          header = buf.byteslice(pos, header_len)
          if (semi = header.index(';'))
            chunk_hex = header.byteslice(0, semi).sub(/[ \t]+\z/, '')
            chunk_ext = header.byteslice(semi, header.bytesize - semi)
            unless CHUNK_EXT_VALID.match?(chunk_ext)
              raise HttpParserError, "Invalid chunk extension"
            end
          else
            chunk_hex = header
          end

          unless CHUNK_SIZE_VALID.match?(chunk_hex)
            err_msg = !chunk_hex.empty? ?
              "Invalid chunk size: '#{chunk_hex}'" :
              "Chunk size cannot be empty or nil"
            raise HttpParserError, err_msg
          end

          len = chunk_hex.to_i(16)
          chunk_hex_len = chunk_hex.bytesize
        end

        pos = lf + 1

        if len == 0
          @in_last_chunk = true
          @body.rewind
          if pos + 2 == buf_size && buf.getbyte(pos) == 13 && buf.getbyte(pos + 1) == 10
            @prev_chunk = ""
            @buffer = nil
            set_ready
            return true
          end
          return finish_last_chunk(pos < buf_size ? buf.byteslice(pos, buf_size - pos) : EMPTY_BINARY)
        end

        # Track the excess as a function of the size of the
        # header vs the size of the actual data. Excess can
        # go negative (and is expected to) when the body is
        # significant.
        # The additional of chunk_hex_len and 2 compensates
        # for a client sending 1 byte in a chunked body over
        # a long period of time, making sure that that client
        # isn't accidentally eventually punished.
        @excess_cr += (line_len - len - chunk_hex_len - 2)

        if @excess_cr >= MAX_CHUNK_EXCESS
          raise HttpParserError, "Maximum chunk excess detected"
        end

        need = len + 2
        avail = buf_size - pos

        if avail == 0
          @partial_part_left = need
          next
        end

        if avail >= need
          if buf.getbyte(pos + len) == 13 && buf.getbyte(pos + len + 1) == 10
            write_chunk(buf.byteslice(pos, len))
            pos += need
          else
            raise HttpParserError, "Chunk size mismatch"
          end
        elsif avail <= len
          write_chunk(pos == 0 ? buf : buf.byteslice(pos, avail))
          @partial_part_left = need - avail
          return false
        else # avail == len + 1: edge where we get just \r (or bad byte) without \n
          if buf.getbyte(pos + len) != 13
            raise HttpParserError, "Chunk size mismatch"
          end
          write_chunk(buf.byteslice(pos, len))
          @partial_part_left = 1
          return false
        end
      end

      false
    end

    # Consume the terminator that ends a chunked body. Per RFC 9112 §7.1.2
    # this is either a bare CRLF or an optional trailer section ending in
    # CRLF*2. Puma does not surface trailers, so we skip past them. Bytes
    # past the terminator belong to the next pipelined request.
    def finish_last_chunk(rest)
      rest = rest.b unless rest.encoding == Encoding::BINARY
      if rest.start_with?(CHUNK_VALID_ENDING)
        trailer_end = CHUNK_VALID_ENDING_SIZE
      elsif rest.start_with?("\n")
        @env[HTTP_CONNECTION] = CLOSE
        raise HttpParserError, "Invalid chunk trailer: bare LF"
      elsif idx = rest.index(CHUNK_TRAILER_END)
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
        @prev_chunk = rest.dup
        return false
      end

      if trailer_end.nil? || trailer_end > MAX_CHUNK_HEADER_SIZE
        @env[HTTP_CONNECTION] = CLOSE
        raise HttpParserError, "maximum size of chunk trailer exceeded"
      end

      @prev_chunk = ""
      if trailer_end < rest.bytesize
        @buffer = rest.byteslice(trailer_end, rest.bytesize - trailer_end)
      else
        @buffer = nil
      end
      set_ready
      true
    end

    def set_ready
      if @body_read_start
        @env[REQUEST_BODY_WAIT] = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond) - @body_read_start
      end
      @requests_served += 1
      @ready = true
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
