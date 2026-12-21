# frozen_string_literal: true

require_relative "helper"

begin
  require_relative "../cops/no_rescue_standard_error"
rescue LoadError
end

class TestCopNoRescueStandardError < PumaTest
  def setup
    skip "RuboCop not available" unless defined?(RuboCop::Cop::Puma::NoRescueStandardError)
  end

  def offenses_for(source)
    cop = RuboCop::Cop::Puma::NoRescueStandardError.new
    processed = RuboCop::ProcessedSource.new(source, 3.0)
    commissioner = RuboCop::Cop::Commissioner.new([cop], [], raise_error: true)
    commissioner.investigate(processed).offenses
  end

  def test_flags_explicit_standard_error
    offenses = offenses_for(<<~RUBY)
      begin
        foo
      rescue StandardError => e
        bar(e)
      end
    RUBY

    assert_equal 1, offenses.size
    assert_equal "Puma/NoRescueStandardError", offenses.first.cop_name
  end

  def test_flags_toplevel_standard_error
    offenses = offenses_for(<<~RUBY)
      begin
        foo
      rescue ::StandardError
        bar
      end
    RUBY

    assert_equal 1, offenses.size
  end

  def test_flags_standard_error_in_multi_rescue
    offenses = offenses_for(<<~RUBY)
      begin
        foo
      rescue IOError, StandardError
        bar
      end
    RUBY

    assert_equal 1, offenses.size
  end

  def test_flags_bare_rescue
    offenses = offenses_for(<<~RUBY)
      begin
        foo
      rescue
        bar
      end
    RUBY

    assert_equal 1, offenses.size
  end

  def test_flags_bare_rescue_with_variable
    offenses = offenses_for(<<~RUBY)
      begin
        foo
      rescue => e
        bar(e)
      end
    RUBY

    assert_equal 1, offenses.size
  end

  def test_flags_modifier_rescue
    offenses = offenses_for("foo rescue nil\n")

    assert_equal 1, offenses.size
  end

  def test_allows_specific_exception_classes
    offenses = offenses_for(<<~RUBY)
      begin
        foo
      rescue IOError, SystemCallError => e
        bar(e)
      end
    RUBY

    assert_empty offenses
  end

  def test_allows_namespaced_standard_error
    offenses = offenses_for(<<~RUBY)
      begin
        foo
      rescue MyNamespace::StandardError
        bar
      end
    RUBY

    assert_empty offenses
  end
end
