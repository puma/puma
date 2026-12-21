# frozen_string_literal: true

require 'rubocop'

module RuboCop
  module Cop
    module Puma
      # Bans rescuing StandardError (explicitly, via bare `rescue`, or via
      # modifier `rescue`). Rescue specific exception classes instead, or add
      # an inline `# rubocop:disable Puma/NoRescueStandardError` comment at
      # genuine error boundaries (e.g. Rack app, user hook, or thread loop).
      class NoRescueStandardError < Base
        MSG = 'Avoid rescuing StandardError; rescue specific exception classes instead.'

        def_node_matcher :standard_error_const?, <<~PATTERN
          (const {nil? cbase} :StandardError)
        PATTERN

        def on_resbody(node)
          if node.exceptions.empty?
            add_offense(node.loc.keyword)
          else
            node.exceptions.each do |exception|
              add_offense(exception) if standard_error_const?(exception)
            end
          end
        end
      end
    end
  end
end
