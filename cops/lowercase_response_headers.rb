# frozen_string_literal: true

require 'rubocop'

module RuboCop
  module Cop
    module Puma
      # Ensures HTTP response header names defined in Puma's library code are
      # lowercase, matching Rack 3 and Puma 7+ conventions.
      #
      # Checks:
      # 1. Raw HTTP/1.x response strings containing uppercase header names.
      # 2. HTTP header-line / header-prefix literals (e.g. `"Content-Length: "`,
      #    `"Connection: close\r\n"`, `"Date: #{...}\r\n"`).
      # 3. Rack response tuples `[status, { 'Header' => ... }, body]` with
      #    uppercase header keys.
      class LowercaseResponseHeaders < Base
        MSG = 'Use lowercase HTTP response header names (found `%<name>s`).'

        HEADER_PREFIX_RE = /\A([A-Za-z][A-Za-z0-9-]*): /
        HTTP_RESPONSE_RE = /\AHTTP\/1\.[01] /

        def on_str(node)
          return if node.parent&.dstr_type?

          check_string_value(node, node.value)
        end

        def on_dstr(node)
          first = node.children.first
          last = node.children.last
          return unless first&.str_type? && last&.str_type?

          first_val = first.value
          last_val = last.value

          if HTTP_RESPONSE_RE.match?(first_val)
            check_http_response_string(node, first_val)
          elsif last_val.end_with?("\r\n") && (m = HEADER_PREFIX_RE.match(first_val))
            name = m[1]
            add_offense(node, message: format(MSG, name: name)) if /[A-Z]/.match?(name)
          end
        end

        def on_array(node)
          return unless node.children.length == 3

          status, headers, _body = node.children
          return unless status.int_type? && (100..599).cover?(status.value)
          return unless headers.hash_type?

          headers.pairs.each do |pair|
            key = pair.key
            next unless key.str_type?

            if /[A-Z]/.match?(key.value)
              add_offense(key, message: format(MSG, name: key.value))
            end
          end
        end

        private

        def check_string_value(node, val)
          if HTTP_RESPONSE_RE.match?(val)
            check_http_response_string(node, val)
          elsif val.end_with?("\r\n") || (val.end_with?(': ') && val.include?('-'))
            if (m = HEADER_PREFIX_RE.match(val))
              name = m[1]
              add_offense(node, message: format(MSG, name: name)) if /[A-Z]/.match?(name)
            end
          end
        end

        def check_http_response_string(node, val)
          head = val.split("\r\n\r\n", 2).first
          head.split("\r\n").drop(1).each do |line|
            next unless line.include?(':')

            name = line.split(':', 2).first
            if /[A-Z]/.match?(name)
              add_offense(node, message: format(MSG, name: name))
              break
            end
          end
        end
      end
    end
  end
end
