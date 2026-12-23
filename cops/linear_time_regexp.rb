# frozen_string_literal: true

require 'rubocop'

module RuboCop
  module Cop
    module Puma
      # Requires every regexp literal to be matchable in linear time, as
      # reported by `Regexp.linear_time?`, so that no input can trigger
      # catastrophic backtracking.
      #
      # Interpolated constants are resolved when they are assigned a regexp
      # or string literal in the same file. Regexps with any other
      # interpolation cannot be checked and are skipped. The cop does nothing
      # on Rubies without `Regexp.linear_time?` (< 3.3).
      class LinearTimeRegexp < Base
        MSG = 'Regexp cannot be matched in linear time (`Regexp.linear_time?` is false).'

        def on_regexp(node)
          return unless Regexp.respond_to?(:linear_time?)

          regexp = build(node)
          add_offense(node) if regexp && !Regexp.linear_time?(regexp)
        end

        private

        def build(node)
          parts = node.children[0...-1].map { |child| part(child) }
          return if parts.include?(nil)

          Regexp.new(parts.join, node.options)
        end

        def part(node)
          return node.value if node.str_type?
          return unless node.begin_type? && node.children.one? && node.children.first.const_type?

          value = constant_value(node.children.first)
          value = value.receiver if value&.send_type? && value.method?(:freeze)
          case value&.type
          when :regexp then build(value)&.to_s
          when :str then value.value
          end
        end

        def constant_value(const)
          return unless const.namespace.nil?

          processed_source.ast.each_node(:casgn).find { |casgn| casgn.name == const.short_name }&.expression
        end
      end
    end
  end
end
