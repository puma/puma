# frozen_string_literal: true

require_relative "helper"

require "puma/app/status"
require "rack"

class TestAppStatus < PumaTest
  class FakeServer
    def initialize
      @status = :running
    end

    attr_reader :status

    def stop
      @status = :stop
    end

    def halt
      @status = :halt
    end

    def stats
      {}
    end
  end

  def setup
    @server = FakeServer.new
    @app = Puma::App::Status.new(@server)
  end

  def lint(uri, opts = {})
    app = Rack::Lint.new @app
    mock_env = Rack::MockRequest.env_for(uri, opts)
    app.call mock_env
  end

  def test_bad_token
    @app.instance_variable_set(:@auth_token, "abcdef")

    status, _, _ = lint('/whatever')

    assert_equal 403, status
  end

  def test_good_token
    @app.instance_variable_set(:@auth_token, "abcdef")

    status, _, _ = lint('/whatever?token=abcdef')

    assert_equal 404, status
  end

  def test_multiple_params
    @app.instance_variable_set(:@auth_token, "abcdef")

    status, _, _ = lint('/whatever?foo=bar&token=abcdef')

    assert_equal 404, status
  end

  def test_unsupported
    status, _, _ = lint('/not-real')

    assert_equal 404, status
  end

  def test_stop
    status, _ , app = lint('/stop')

    assert_equal :stop, @server.status
    assert_equal 200, status
    assert_equal ['{ "status": "ok" }'], app.enum_for.to_a
  end

  def test_halt
    status, _ , app = lint('/halt')

    assert_equal :halt, @server.status
    assert_equal 200, status
    assert_equal ['{ "status": "ok" }'], app.enum_for.to_a
  end

  def test_stats
    status, _ , app = lint('/stats')

    assert_equal 200, status
    assert_equal ['{}'], app.enum_for.to_a
  end

  def test_nested_command_does_not_stop_server
    status, _, body = lint('/stats/stop')

    assert_equal :running, @server.status
    assert_equal 404, status
    assert_equal ['Unsupported action'], body.enum_for.to_a
  end

  def test_nested_command_requires_authentication_before_rejection
    @app = Puma::App::Status.new(@server, token: 'admin')

    assert_equal 403, lint('/a/b/stats').first
    assert_equal 404, lint('/a/b/stats?token=admin').first
  end

  def test_disabled_command
    @app = Puma::App::Status.new(@server, data_only: true)

    status, _ , app = lint('/stats')

    assert_equal 200, status
    assert_equal ['{}'], app.enum_for.to_a

    status, _ , app = lint('/gc-stats')

    assert_equal 200, status

    status, _ , app = lint('/stop')

    assert_equal :running, @server.status
    assert_equal 404, status
    assert_equal ['Command "stop" unavailable'], app.enum_for.to_a
  end

  def test_data_token
    @app = Puma::App::Status.new(@server, token: "admin", data_token: "readonly")

    status, _, _ = lint('/stats')
    assert_equal 403, status

    status, _, _ = lint('/stats?token=wrong')
    assert_equal 403, status

    status, _, app = lint('/stats?token=readonly')
    assert_equal 200, status
    assert_equal ['{}'], app.enum_for.to_a

    status, _, _ = lint('/gc-stats?token=readonly')
    assert_equal 200, status

    status, _, _ = lint('/stop?token=readonly')
    assert_equal 403, status
    assert_equal :running, @server.status

    status, _, _ = lint('/halt?token=readonly')
    assert_equal 403, status
    assert_equal :running, @server.status

    status, _, _ = lint('/unknown?token=readonly')
    assert_equal 403, status

    status, _, _ = lint('/stats?token=admin')
    assert_equal 200, status

    status, _, _ = lint('/stop?token=admin')
    assert_equal 200, status
    assert_equal :stop, @server.status
  end

  def test_data_token_none
    @app = Puma::App::Status.new(@server, token: "admin", data_token: :none)

    status, _, app = lint('/stats')
    assert_equal 200, status
    assert_equal ['{}'], app.enum_for.to_a

    status, _, _ = lint('/gc-stats')
    assert_equal 200, status

    status, _, _ = lint('/stop')
    assert_equal 403, status
    assert_equal :running, @server.status

    status, _, _ = lint('/halt')
    assert_equal 403, status
    assert_equal :running, @server.status

    status, _, _ = lint('/stop?token=admin')
    assert_equal 200, status
    assert_equal :stop, @server.status
  end

  def test_data_token_none_string
    @app = Puma::App::Status.new(@server, token: "admin", data_token: "none")

    status, _, app = lint('/stats')
    assert_equal 200, status
    assert_equal ['{}'], app.enum_for.to_a

    status, _, _ = lint('/gc-stats')
    assert_equal 200, status

    status, _, _ = lint('/stop')
    assert_equal 403, status
    assert_equal :running, @server.status

    status, _, _ = lint('/stop?token=admin')
    assert_equal 200, status
    assert_equal :stop, @server.status
  end

  def test_data_token_empty_string_fails_closed
    @app = Puma::App::Status.new(@server, token: "admin", data_token: "")

    status, _, _ = lint('/stats')
    assert_equal 403, status

    status, _, _ = lint('/stats?token=')
    assert_equal 403, status

    status, _, _ = lint('/stats?token=admin')
    assert_equal 200, status
  end

  def test_data_token_with_data_only
    @app = Puma::App::Status.new(@server, token: "admin", data_token: "readonly", data_only: true)

    status, _, _ = lint('/stats?token=readonly')
    assert_equal 200, status

    status, _, _ = lint('/stop?token=readonly')
    assert_equal 403, status

    status, _, _ = lint('/stop?token=admin')
    assert_equal 404, status
    assert_equal :running, @server.status
  end

  def test_bearer_header_auth_token
    @app = Puma::App::Status.new(@server, token: "abcdef")

    assert_equal 200, lint('/stats', 'HTTP_AUTHORIZATION' => 'Bearer abcdef').first
    assert_equal 200, lint('/stats', 'HTTP_AUTHORIZATION' => 'bearer abcdef').first
    assert_equal 200, lint('/stats', 'HTTP_AUTHORIZATION' => 'BEARER abcdef').first
    assert_equal 403, lint('/stats', 'HTTP_AUTHORIZATION' => 'Bearer wrong').first
    assert_equal 403, lint('/stats', 'HTTP_AUTHORIZATION' => 'Bearer ').first
    assert_equal 403, lint('/stats', 'HTTP_AUTHORIZATION' => 'Bearer').first

    status, _, _ = lint('/stop', 'HTTP_AUTHORIZATION' => 'Bearer abcdef')
    assert_equal 200, status
    assert_equal :stop, @server.status
  end

  def test_bearer_header_data_token
    @app = Puma::App::Status.new(@server, token: "admin", data_token: "readonly")

    assert_equal 200, lint('/stats', 'HTTP_AUTHORIZATION' => 'Bearer readonly').first
    assert_equal 200, lint('/gc-stats', 'HTTP_AUTHORIZATION' => 'bearer readonly').first
    assert_equal 403, lint('/stop', 'HTTP_AUTHORIZATION' => 'Bearer readonly').first
    assert_equal :running, @server.status
    assert_equal 200, lint('/stop', 'HTTP_AUTHORIZATION' => 'Bearer admin').first
    assert_equal :stop, @server.status
  end

  def test_bearer_header_with_long_run_of_blanks
    @app = Puma::App::Status.new(@server, token: 'abcdef')

    start = Process.clock_gettime Process::CLOCK_MONOTONIC
    assert_equal 403, lint('/stats', 'HTTP_AUTHORIZATION' => "Bearer#{' ' * 40_000}\n").first
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, 1
  end

  def test_non_bearer_authorization_ignored
    @app = Puma::App::Status.new(@server, token: "admin", data_token: "readonly")

    assert_equal 200, lint('/stats?token=admin', 'HTTP_AUTHORIZATION' => 'Basic dXNlcjpwYXNz').first
    assert_equal 200, lint('/stats?token=readonly', 'HTTP_AUTHORIZATION' => 'Basic dXNlcjpwYXNz').first
    assert_equal 200, lint('/stats?token=admin', 'HTTP_AUTHORIZATION' => 'BearerToken wrong').first
    assert_equal 403, lint('/stats', 'HTTP_AUTHORIZATION' => 'Basic dXNlcjpwYXNz').first
  end

  def test_bearer_header_authoritative_over_query_token
    @app = Puma::App::Status.new(@server, token: "admin", data_token: "readonly")

    assert_equal 403, lint('/stats?token=admin', 'HTTP_AUTHORIZATION' => 'Bearer wrong').first
    assert_equal 403, lint('/stats?token=readonly', 'HTTP_AUTHORIZATION' => 'Bearer wrong').first
    assert_equal 403, lint('/stats?token=admin', 'HTTP_AUTHORIZATION' => 'Bearer ').first
    assert_equal 403, lint('/stats?token=admin', 'HTTP_AUTHORIZATION' => 'Bearer').first
    assert_equal 403, lint('/stats?token=admin', 'HTTP_AUTHORIZATION' => 'Basic Zm9v, Bearer wrong').first
    assert_equal 403, lint('/stats?token=admin', 'HTTP_AUTHORIZATION' => "Bearer wrong\nfoo").first
    assert_equal 403, lint('/stats?token=admin', 'HTTP_AUTHORIZATION' => "Bearer\nadmin").first
    assert_equal 403, lint('/stop?token=admin', 'HTTP_AUTHORIZATION' => 'Bearer readonly').first
    assert_equal :running, @server.status
  end

  def test_non_string_tokens_fail_closed
    @app = Puma::App::Status.new(@server, token: 12345, data_token: :other)

    assert_equal 403, lint('/stats', 'HTTP_AUTHORIZATION' => 'Bearer 12345').first
    assert_equal 403, lint('/stats?token=12345').first
  end
end
