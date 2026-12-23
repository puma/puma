# frozen_string_literal: true

require_relative "helper"

class TestHelper < PumaTest
  def test_with_temp_env
    original_puma_debug_env = ENV["PUMA_DEBUG"]

    with_temp_env({ "PUMA_DEBUG": "1" }, { "APP_ENV" => "test" }) do
      refute_equal original_puma_debug_env, ENV["PUMA_DEBUG"]
      assert_equal "1", ENV["PUMA_DEBUG"]
      assert_equal "test", ENV["APP_ENV"]
    end

    assert_operator original_puma_debug_env, :==, ENV["PUMA_DEBUG"]
    refute ENV.key?("APP_ENV"), "Expected the APP_ENV key to be removed"
  end

  def test_io_parallel_oversubscription_thread_count
    assert_equal 2, PumaTestParallelism.io_thread_count(cpus: 1, env: {}, jruby: false)
    assert_equal 4, PumaTestParallelism.io_thread_count(cpus: 2, env: {}, jruby: false)
    assert_equal 8, PumaTestParallelism.io_thread_count(cpus: 4, env: {}, jruby: false)
    assert_equal 16, PumaTestParallelism.io_thread_count(cpus: 8, env: {}, jruby: false)
    assert_equal 16, PumaTestParallelism.io_thread_count(cpus: 12, env: {}, jruby: false)
    assert_equal 24, PumaTestParallelism.io_thread_count(cpus: 24, env: {}, jruby: false)

    assert_nil PumaTestParallelism.io_thread_count(cpus: 4, env: { "MT_CPU" => "2" }, jruby: false)
    assert_nil PumaTestParallelism.io_thread_count(cpus: 4, env: { "N" => "1" }, jruby: false)
    assert_nil PumaTestParallelism.io_thread_count(cpus: 4, env: { "PUMA_MEMCHECK" => "true" }, jruby: false)
    assert_nil PumaTestParallelism.io_thread_count(cpus: 4, env: {}, jruby: true)
  end
end
