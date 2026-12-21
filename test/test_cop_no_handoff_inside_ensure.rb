# frozen_string_literal: true

require_relative "helper"

begin
  require_relative "../cops/no_handoff_inside_ensure"
rescue LoadError
end

class TestCopNoHandoffInsideEnsure < PumaTest
  def setup
    skip "RuboCop not available" unless defined?(RuboCop::Cop::Puma::NoHandoffInsideEnsure)
  end

  def offenses_for(source)
    cop = RuboCop::Cop::Puma::NoHandoffInsideEnsure.new
    processed = RuboCop::ProcessedSource.new(source, 3.0)
    commissioner = RuboCop::Cop::Commissioner.new([cop], [], raise_error: true)
    commissioner.investigate(processed).offenses
  end

  def test_flags_reactor_add_inside_begin_ensure
    offenses = offenses_for(<<~RUBY)
      begin
        @reactor.add(client)
      ensure
        cleanup(client)
      end
    RUBY

    assert_equal 1, offenses.size
    assert_equal "Puma/NoHandoffInsideEnsure", offenses.first.cop_name
    assert_includes offenses.first.message, "@reactor.add"
  end

  def test_flags_thread_pool_push_nested_inside_begin_rescue_ensure
    offenses = offenses_for(<<~RUBY)
      begin
        @thread_pool.with_mutex do
          @thread_pool << client
        end
      rescue IOError
        handle
      ensure
        cleanup(client)
      end
    RUBY

    assert_equal 1, offenses.size
    assert_equal "Puma/NoHandoffInsideEnsure", offenses.first.cop_name
    assert_includes offenses.first.message, "@thread_pool <<"
  end

  def test_flags_handoff_inside_def_ensure
    offenses = offenses_for(<<~RUBY)
      def process(client)
        @reactor.add(client)
      ensure
        cleanup(client)
      end
    RUBY

    assert_equal 1, offenses.size
  end

  def test_flags_safe_navigation_and_parenthesized_receivers
    offenses = offenses_for(<<~RUBY)
      begin
        @reactor&.add(client)
        @thread_pool&.<<(client)
        (@reactor).add(client)
      ensure
        cleanup(client)
      end
    RUBY

    assert_equal 3, offenses.size
  end

  def test_flags_unconditional_cleanup_alongside_conditional_close
    offenses = offenses_for(<<~RUBY)
      begin
        @reactor.add(client)
      ensure
        client.io_buffer.reset
        close_client_safely(client) if owned
      end
    RUBY

    assert_equal 1, offenses.size
  end

  def test_allows_outer_conditional_close_guard
    offenses = offenses_for(<<~RUBY)
      def process(client)
        owned = true
        if @reactor.add(client)
          owned = false
        end
      ensure
        close_client_safely(client) if owned
      end
    RUBY

    assert_empty offenses
  end

  def test_allows_self_and_parenthesized_conditional_close_guard
    offenses = offenses_for(<<~RUBY)
      def process(client)
        owned = true
        owned = false if @reactor.add(client)
      ensure
        (self.close_client_safely(client) if owned)
      end
    RUBY

    assert_empty offenses
  end

  def test_flags_side_effecting_or_negated_conditional_close_guard
    offenses = offenses_for(<<~RUBY)
      def process(client)
        @reactor.add(client)
      ensure
        close_client_safely(client) if (client.reset; owned)
      end
    RUBY
    assert_equal 1, offenses.size

    negated = offenses_for(<<~RUBY)
      def process(client)
        @reactor.add(client)
      ensure
        close_client_safely(client) if !owned
      end
    RUBY
    assert_equal 1, negated.size
  end

  def test_allows_handoff_after_begin_ensure
    offenses = offenses_for(<<~RUBY)
      next_action = begin
        :reactor
      ensure
        cleanup(client)
      end
      @reactor.add(client) if next_action == :reactor
      @thread_pool << client if next_action == :requeue
    RUBY

    assert_empty offenses
  end

  def test_allows_handoff_inside_begin_rescue_without_ensure
    offenses = offenses_for(<<~RUBY)
      begin
        @thread_pool << client
      rescue ThreadError
        true
      end
    RUBY

    assert_empty offenses
  end

  def test_allows_handoff_inside_ensure_branch_itself
    offenses = offenses_for(<<~RUBY)
      begin
        work
      ensure
        @reactor.add(client)
      end
    RUBY

    assert_empty offenses
  end
end
