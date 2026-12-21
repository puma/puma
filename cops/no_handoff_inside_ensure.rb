# frozen_string_literal: true

require 'rubocop'

module RuboCop
  module Cop
    module Puma
      # Bans transferring Puma::Client ownership (`@reactor.add` or
      # `@thread_pool <<`) inside a `begin ... ensure` (or `def ... ensure`)
      # body unless the `ensure` branch is solely a conditional
      # `close_client_safely(...)` ownership guard. Any unconditional `ensure`
      # cleanup runs after another thread may already own the client, creating
      # a use-after-handoff race (see puma#4475).
      class NoHandoffInsideEnsure < Base
        MSG = 'Do not hand off a client via `%<call>s` inside a block with `ensure`; ' \
              'record the next action and transfer ownership after `ensure` completes.'

        def_node_matcher :conditional_close_node?, <<~PATTERN
          (if {(lvar _) (ivar _)} (send {nil? self} :close_client_safely ...) nil?)
        PATTERN

        def on_send(node)
          call = client_handoff_call(node)
          return unless call
          return unless inside_unsafe_ensure_body?(node)

          add_offense(node, message: format(MSG, call: call))
        end
        alias on_csend on_send

        private

        def client_handoff_call(node)
          receiver = unwrap_parens(node.receiver)
          return unless receiver&.ivar_type?

          op = node.csend_type? ? '&.' : '.'
          case [receiver.children.first, node.method_name]
          when [:@reactor, :add]
            "@reactor#{op}add"
          when [:@thread_pool, :<<]
            node.csend_type? ? '@thread_pool&.<<' : '@thread_pool <<'
          end
        end

        def unwrap_parens(node)
          node = node.children.first while node&.begin_type? && node.children.size == 1
          node
        end

        def inside_unsafe_ensure_body?(node)
          current = node
          while (parent = current.parent)
            break if parent.type?(:def, :defs, :class, :module)
            if parent.ensure_type? && parent.children.first.equal?(current)
              return true unless conditional_close_node?(unwrap_parens(parent.branch))
            end

            current = parent
          end
          false
        end
      end
    end
  end
end
