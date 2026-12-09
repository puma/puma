# frozen_string_literal: true

module Puma

  #———————————————————————— DO NOT USE — this class is for internal use only ———


  # This module is included in `Client`.  It contains code to process the `env`
  # before it is passed to the app.
  #
  module ClientEnv # :nodoc:

    include Puma::Const

    def validate_env
      if @env[REQUEST_URI] == '*' && @env[REQUEST_METHOD] != 'OPTIONS'
        @error_status_code = 400
        @env[HTTP_CONNECTION] = CLOSE
        raise HttpParserError, "Invalid request-target '*' for #{@env[REQUEST_METHOD]}"
      end

      missing_host = if @has_parser_flags
        (@parser_flags & (FLAG_IS_HTTP_10 | FLAG_HAS_HOST)) == 0
      else
        @env[SERVER_PROTOCOL] != HTTP_10 && !@env.key?(HTTP_HOST)
      end

      if missing_host
        @error_status_code = 400
        @env[HTTP_CONNECTION] = CLOSE
        raise HttpParserError, "Missing Host header"
      end

      target = @env[REQUEST_URI]
      if target.include?('%') && /%(?![0-9a-fA-F]{2})/n.match?(target)
        @error_status_code = 400
        @env[HTTP_CONNECTION] = CLOSE
        raise HttpParserError, "Invalid percent encoding in request-target"
      end

      unless @env[REQUEST_PATH]
        scheme, _, host, = begin
          URI.split(target)
        rescue URI::InvalidURIError
          raise Puma::HttpParserError
        end

        if scheme
          scheme_lwr = scheme.downcase
          unless scheme_lwr == HTTP || scheme_lwr == HTTPS
            return if @env[REQUEST_METHOD] == 'CONNECT' && !target.include?('://')
            @error_status_code = target.include?('://') ? 421 : 400
            @env[HTTP_CONNECTION] = CLOSE
            raise HttpParserError, "Unsupported request-target"
          end
          if host.nil? || host.empty?
            @error_status_code = 400
            @env[HTTP_CONNECTION] = CLOSE
            raise HttpParserError, "Invalid request-target: empty host"
          end
        end
      end
    end

    # Given a Hash +@env+ for the request, add
    # and fixup keys to comply with Rack's env guidelines.
    #
    def normalize_env
      env = @env
      cached_default_port = nil
      host_overridden = false

      req_path = env[REQUEST_PATH]
      unless req_path
        # it might be a dumbass full host request header
        uri = begin
          URI::Generic.new(*URI.split(env[REQUEST_URI]))
        rescue URI::InvalidURIError
          raise Puma::HttpParserError
        end

        # RFC 9112 §3.2.2: when an origin server receives an absolute-form
        # request-target, it MUST ignore the received Host header field and
        # instead use the host information of the request-target.
        if uri.scheme && uri.host && !uri.host.empty?
          env[HTTP_HOST] = uri.port ? "#{uri.host}:#{uri.port}" : uri.host
          host_overridden = true
        end

        req_path = uri.path
        env[REQUEST_PATH] = req_path

        # A nil env value will cause a LintError (and fatal errors elsewhere),
        # so only set the env value if there actually is a value.
        env[QUERY_STRING] = uri.query if uri.query
      end

      if !host_overridden && @has_parser_flags && (@parser_flags & FLAG_HAS_HOST) != 0
        if (hname = @parser.host_name)
          env[SERVER_NAME] = hname
          hport = @parser.host_port
          if hport.nil?
            env[SERVER_PORT] = (cached_default_port = default_server_port)
          elsif !hport.empty?
            env[SERVER_PORT] = hport
          end
        else
          cached_default_port = normalize_host_ruby(env, env[HTTP_HOST])
        end
      elsif (host = env[HTTP_HOST])
        if host == @cached_host
          env[SERVER_NAME] = @cached_server_name
          if @cached_server_port.nil?
            env[SERVER_PORT] = (cached_default_port = default_server_port)
          elsif @cached_server_port
            env[SERVER_PORT] = @cached_server_port
          end
        else
          cached_default_port = normalize_host_ruby(env, host)
        end
      else
        env[SERVER_NAME] = LOCALHOST
        env[SERVER_PORT] = (cached_default_port = default_server_port)
      end

      env[PATH_INFO] = req_path.is_a?(::String) ? req_path : req_path.to_s # #to_s in case it's nil

      # From https://www.ietf.org/rfc/rfc3875 :
      # "Script authors should be aware that the REMOTE_ADDR and
      # REMOTE_HOST meta-variables (see sections 4.1.8 and 4.1.9)
      # may not identify the ultimate source of the request.
      # They identify the client for the immediate request to the
      # server; that client may be a proxy, gateway, or other
      # intermediary acting on behalf of the actual source client."
      #

      unless env.key?(REMOTE_ADDR)
        if @peerip && !@peerip.empty? && !@remote_addr_header
          addr = @peerip
        else
          begin
            addr = peerip
          rescue Errno::ENOTCONN
            # Client disconnects can result in an inability to get the
            # peeraddr from the socket; default to unspec.
            if peer_family == Socket::AF_INET6
              addr = UNSPECIFIED_IPV6
            else
              addr = UNSPECIFIED_IPV4
            end
          end

          # Set unix socket addrs to localhost
          if addr.empty?
            addr = peer_family == Socket::AF_INET6 ? LOCALHOST_IPV6 : LOCALHOST_IPV4
          end
        end

        env[REMOTE_ADDR] = addr
      end

      # The legacy HTTP_VERSION header can be sent as a client header.
      # Rack v4 may remove using HTTP_VERSION.  If so, remove this line.
      env[HTTP_VERSION] = env[SERVER_PROTOCOL] if @env_set_http_version

      env[PUMA_SOCKET] = @io

      if env[HTTPS_KEY] && @io.peercert
        env[PUMA_PEERCERT] = @io.peercert
      end

      env[HIJACK_P] = true
      env[HIJACK] = (@full_hijack_proc ||= -> { full_hijack })

      input = @body.nil? || @body.equal?(Client::EmptyBody) ? @empty_rack_input : @body
      env[RACK_INPUT] = input if input
      env[RACK_URL_SCHEME] ||= (cached_default_port || default_server_port) == PORT_443 ? HTTPS : HTTP
    end

    # Fixup any headers with `,` in the name to have `_` now. We emit
    # headers with `,` in them during the parse phase to avoid ambiguity
    # with the `-` to `_` conversion for critical headers. But here for
    # compatibility, we'll convert them back. This code is written to
    # avoid allocation in the common case (ie there are no headers
    # with `,` in their names), that's why it has the extra conditionals.
    #
    # @note If underscore headers are disallowed, `,` headers are discarded.
    #       Otherwise, if a normalized version of a `,` header already exists, we
    #       ignore the `,` version. This prevents clobbering headers managed by
    #       proxies but not by clients (Like X-Forwarded-For).
    #
    # @version 5.0.3
    #
    def req_env_post_parse
      env = @env

      if !@has_parser_flags || (@parser_flags & FLAG_HAS_UNDERSCORE) != 0
        to_delete = nil
        to_add = nil
        underscore_headers = nil

        env.each do |k, v|
          next unless k.start_with?("HTTP_") && k.include?(",")

          (underscore_headers ||= []) << k.delete_prefix("HTTP_").tr("_,", "-_")
          next if @allow_underscore_headers && UNMASKABLE_HEADERS.key?(k)

          (to_delete ||= []) << k
          next unless @allow_underscore_headers

          new_k = k.tr(",", "_")
          next if env.key?(new_k)

          (to_add ||= {})[new_k] = v
        end

        env[PUMA_UNDERSCORE_HEADERS] = underscore_headers if underscore_headers

        if to_delete # rubocop:disable Style/SafeNavigation
          to_delete.each { |k| env.delete(k) }
        end

        if to_add
          env.merge! to_add
        end
      end

      # A rack extension. If the app writes #call'ables to this
      # array, we will invoke them when the request is done.
      #
      env[RACK_AFTER_REPLY] ||= []
      env[RACK_RESPONSE_FINISHED] ||= []
    end

    HTTP_ON_VALUES = { "on" => true, HTTPS => true }
    private_constant :HTTP_ON_VALUES

    # @return [Puma::Const::PORT_443,Puma::Const::PORT_80]
    #
    def default_server_port
      if (https = @env[HTTPS_KEY]) && HTTP_ON_VALUES[https]
        return PORT_443
      end

      if @has_parser_flags && (@parser_flags & FLAG_HAS_PROXY_HTTPS) == 0
        return PORT_80
      end

      if @env[HTTP_X_FORWARDED_PROTO]&.start_with?(HTTPS) ||
          @env[HTTP_X_FORWARDED_SCHEME] == HTTPS ||
          @env[HTTP_X_FORWARDED_SSL] == "on"
        PORT_443
      else
        PORT_80
      end
    end

    def normalize_host_ruby(env, host)
      if colon = host.rindex("]:") # IPV6 with port
        name = -host.byteslice(0, colon + 1)
        port = colon + 2 < host.bytesize ? -host.byteslice(colon + 2, host.bytesize) : false
      elsif !host.start_with?("[") && (colon = host.index(":")) # not hostname or IPV4 with port
        name = -host.byteslice(0, colon)
        port = colon + 1 < host.bytesize ? -host.byteslice(colon + 1, host.bytesize) : false
      else
        name = -host
        port = nil
      end

      @cached_host = -host
      @cached_server_name = name
      @cached_server_port = port
      env[SERVER_NAME] = name
      if port.nil?
        env[SERVER_PORT] = default_server_port
      elsif port
        env[SERVER_PORT] = port
        nil
      end
    end
    private :normalize_host_ruby
  end
end
