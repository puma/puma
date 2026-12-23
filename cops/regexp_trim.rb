# frozen_string_literal: true

require 'rubocop'

module RuboCop
  module Cop
    module Puma
      # Bans `sub`/`gsub` calls that only trim a run of characters from the
      # start or end of a string, such as `str.gsub(/\A[ \t]+|[ \t]+\z/, '')`.
      # Trim with string operations instead, so the regexp engine never runs
      # on unvalidated input.
      #
      # The pattern may be a regexp literal or a constant assigned a regexp
      # literal in the same file.
      class RegexpTrim < Base
        MSG = 'Trim characters with a string operation instead of a regexp.'
        RESTRICT_ON_SEND = %i[sub sub! gsub gsub!].freeze

        RUN = /(?:\[(?:\\.|[^\]\\])+\]|\\s)[+*]/
        TRIM = /\A(?:(?:\\A|\^)#{RUN}|#{RUN}(?:\\[zZ]|\$))\z/

        def_node_matcher :removal_pattern, '(send _ _ ${regexp const} (str empty?))'

        def on_send(node)
          pattern = removal_pattern(node)
          pattern = constant_value(pattern) if pattern&.const_type?
          return unless pattern&.regexp_type? && !pattern.interpolation?

          alternatives = pattern.content.split('|')
          add_offense(node) if alternatives.any? && alternatives.all? { |alt| TRIM.match?(alt) }
        end

        private

        def constant_value(const)
          value = processed_source.ast.each_node(:casgn).find { |casgn| casgn.name == const.short_name }&.expression
          value&.send_type? && value.method?(:freeze) ? value.receiver : value
        end
      end
    end
  end
end
