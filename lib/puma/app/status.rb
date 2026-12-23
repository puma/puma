# frozen_string_literal: true
require_relative '../json_serialization'

begin
  require 'openssl'
rescue LoadError
end

module Puma
  module App
    # Check out {#call}'s source code to see what actions this web application
    # can respond to.
    class Status
      OK_STATUS = '{ "status": "ok" }'.freeze
      READ_ONLY_COMMANDS = %w[gc-stats stats].freeze

      # @param launcher [::Puma::Launcher]
      # @param token [String, nil] the token used for authentication
      # @param data_only [Boolean] if true, restrict to read-only data commands
      # @param data_token [String, Symbol, nil] optional token (or 'none' / :none) for read-only data commands
      #
      def initialize(launcher, token: nil, data_only: false, data_token: nil)
        @launcher = launcher
        @auth_token = token
        @enabled_commands = READ_ONLY_COMMANDS if data_only
        @data_token =
          case data_token
          when '' then nil
          when 'none' then :none
          else data_token
          end
      end

      # most commands call methods in `::Puma::Launcher` based on command in
      # `env['PATH_INFO']`
      def call(env)
        # resp_type is processed by following case statement, return
        # is a number (status) or a string used as the body of a 200 response
        command = env['PATH_INFO'][%r{\A/([^/]+)\z}, 1]

        unless authenticate(env, command)
          return rack_response(403, 'Invalid auth token', 'text/plain')
        end

        if @enabled_commands && !@enabled_commands.include?(command)
          return rack_response(404, "Command #{command.inspect} unavailable", 'text/plain')
        end

        resp_type =
          case command
          when 'stop'
            @launcher.stop ; 200

          when 'halt'
            @launcher.halt ; 200

          when 'restart'
            @launcher.restart ; 200

          when 'phased-restart'
            @launcher.phased_restart ? 200 : 404

          when 'refork'
            @launcher.refork ? 200 : 404

          when 'reload-worker-directory'
            @launcher.send(:reload_worker_directory) ? 200 : 404

          when 'gc'
            GC.start ; 200

          when 'gc-stats'
            Puma::JSONSerialization.generate GC.stat

          when 'stats'
            Puma::JSONSerialization.generate @launcher.stats

          when 'thread-backtraces'
            backtraces = []
            @launcher.thread_status do |name, backtrace|
              backtraces << { name: name, backtrace: backtrace }
            end
            Puma::JSONSerialization.generate backtraces

          else
            return rack_response(404, "Unsupported action", 'text/plain')
          end

        case resp_type
        when String
          rack_response 200, resp_type
        when 200
          rack_response 200, OK_STATUS
        when 404
          str = env['PATH_INFO'][/\/(\S+)/, 1].tr '-', '_'
          rack_response 404, "{ \"error\": \"#{str} not available\" }"
        end
      end

      private

      def authenticate(env, command)
        return true unless @auth_token

        bearer = bearer_token(env)
        return true if token_matches?(env, @auth_token, bearer)
        return false unless @data_token && READ_ONLY_COMMANDS.include?(command)

        @data_token == :none || token_matches?(env, @data_token, bearer)
      end

      def bearer_token(env)
        auth = env['HTTP_AUTHORIZATION']
        return nil unless auth.is_a?(String)

        if auth.byteslice(0, 6).b.casecmp?('Bearer') && ows?(auth.getbyte(6)) && !auth.include?("\r") && !auth.include?("\n")
          start = 7
          start += 1 while ows?(auth.getbyte(start))
          return auth.byteslice(start, auth.bytesize - start)
        end

        return '' if auth.match?(/(?:\A|,\s*)Bearer(?:\s|\z)/i)

        nil
      end

      def ows?(byte)
        byte == 0x20 || byte == 0x09
      end

      def token_matches?(env, expected, bearer)
        if bearer
          secure_compare(bearer, expected)
        else
          env['QUERY_STRING'].to_s.split(/[&;]/).any? do |param|
            param.start_with?('token=') && secure_compare(param.delete_prefix('token='), expected)
          end
        end
      end

      if defined?(OpenSSL) && OpenSSL.respond_to?(:fixed_length_secure_compare)
        def secure_compare(a, b)
          return false unless a.is_a?(String) && b.is_a?(String) && a.bytesize == b.bytesize

          OpenSSL.fixed_length_secure_compare(a, b)
        end
      else
        def secure_compare(a, b)
          return false unless a.is_a?(String) && b.is_a?(String) && a.bytesize == b.bytesize

          res = 0
          a.bytes.zip(b.bytes) { |x, y| res |= x ^ y }
          res == 0
        end
      end

      def rack_response(status, body, content_type='application/json')
        headers = {
          'content-type' => content_type,
          'content-length' => body.bytesize.to_s
        }

        [status, headers, [body]]
      end
    end
  end
end
