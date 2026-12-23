# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"

begin
  require "rack/version"
rescue LoadError
  require "rack"
end

# Black-box end-to-end tests for Rack specification compliance: Rack::Lint,
# rack.response_finished, rack.after_reply, Rack::BodyProxy, Rack::CommonLogger,
# streaming Enumerable bodies, puma.mark_as_io_bound, and empty rack.input.
class TestRackServer < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  STR_1KB = "──#{SecureRandom.hex(507)}─\n".freeze

  def test_rack_lint_passes_on_get_and_large_post
    rackup_source = <<~'RUBY'
      begin
        require "rack/lint"
        require "rack/version"
      rescue LoadError
        require "rack"
      end

      class ServerLint < Rack::Lint
        def call(env)
          if Rack.release < "3"
            check_env(env)
          else
            Wrapper.new(@app, env).check_environment(env)
          end
          @app.call(env)
        end
      end

      use ServerLint
      run lambda { |env|
        body = env["REQUEST_METHOD"] == "POST" ? env["rack.input"].read : ""
        [200, { "content-type" => "text/plain" }, ["path=#{env["PATH_INFO"]} len=#{body.bytesize}"]]
      }
    RUBY

    with_puma_server(rackup_source: rackup_source) do |server|
      stderr_before = server.stderr_line_count
      get_resp = server.request("GET /test/a/b/c HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, get_resp.status
      assert_equal "path=/test/a/b/c len=0", get_resp.body

      payload = "big=#{'x' * (16 * 1024)}"
      post_req =
        "POST /test HTTP/1.1\r\nHost: test.com\r\n" \
        "Content-Type: application/x-www-form-urlencoded\r\n" \
        "Content-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n#{payload}"
      post_resp = server.request(post_req)
      assert_equal 200, post_resp.status
      assert_equal "path=/test len=#{payload.bytesize}", post_resp.body
      assert_empty server.stderr_since(stderr_before)
    end
  end

  def test_rack_response_finished_runs_in_reverse_order_with_error_isolation
    config = <<~'RUBY'
      $stdout.sync = true
      date_header false
      app do |env|
        order = []
        env["rack.response_finished"] << lambda do |c_env, status, headers, error|
          order << [1, c_env.equal?(env), status, headers.is_a?(Hash), error.nil?]
          $stdout.puts("FINISHED_ORDER:#{order.inspect}")
        end
        env["rack.response_finished"] << lambda do |_c_env, _status, _headers, _error|
          order << 2
          raise "Oops"
        end
        env["rack.response_finished"] << lambda do |_c_env, _status, _headers, _error|
          order << 3
        end
        [200, { "x-header" => "Works" }, ["Hello"]]
      end
    RUBY

    with_puma_server(config: config) do |server|
      response = server.request("GET /test HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, response.status
      assert_equal "Hello", response.body

      line = server.wait_for_stdout("FINISHED_ORDER:", timeout: 5)
      assert_equal "FINISHED_ORDER:[3, 2, [1, true, 200, true, true]]\n", line
    end
  end

  def test_rack_response_finished_receives_error_when_app_raises
    config = <<~'RUBY'
      $stdout.sync = true
      date_header false
      app do |env|
        env["rack.response_finished"] << lambda do |c_env, status, headers, error|
          $stdout.puts(
            "FINISHED_ERR:same=#{c_env.equal?(env)} status=#{status} " \
            "headers=#{headers.is_a?(Hash)} err=#{error.class}:#{error.message}"
          )
        end
        raise "rack_response_finished_boom"
      end
    RUBY

    with_puma_server(config: config) do |server|
      response = server.request("GET /test HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 500, response.status

      line = server.wait_for_stdout("FINISHED_ERR:", timeout: 5)
      assert_equal "FINISHED_ERR:same=true status=500 headers=true err=RuntimeError:rack_response_finished_boom\n", line
    end
  end

  def test_after_reply_executes_warns_once_and_keeps_connection_alive_on_error
    config = <<~'RUBY'
      $stdout.sync = true
      date_header false
      app do |env|
        case env["PATH_INFO"]
        when "/ok"
          env["rack.after_reply"] << -> { $stdout.puts("AFTER_REPLY_OK") }
          [200, {}, ["Hello"]]
        when "/error"
          events = []
          env["rack.after_reply"] << -> { events << :before }
          env["rack.after_reply"] << -> { raise ArgumentError, "oops" }
          env["rack.after_reply"] << -> { events << :after; $stdout.puts("AFTER_REPLY_EVENTS:#{events.inspect}") }
          [200, {}, ["Hello"]]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      socket = server.connect
      socket.write("GET /ok HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal "Hello", socket.read_response.body
      assert server.wait_for_stdout("AFTER_REPLY_OK", timeout: 5)

      # An exception inside rack.after_reply must not prevent later hooks from running
      # and must leave the keep-alive connection usable for the next request.
      socket.write("GET /error HTTP/1.1\r\nHost: test.com\r\n\r\n")
      assert_equal "Hello", socket.read_response.body
      assert server.wait_for_stdout("AFTER_REPLY_EVENTS:[:before, :after]", timeout: 5)

      socket.write("GET /ok HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "Hello", socket.read_response.body

      warning_count = server.stderr.scan("rack.after_reply is deprecated and will be removed in Puma v9").size
      assert_equal 1, warning_count
    end
  end

  def test_after_reply_must_be_removed_in_puma_9
    major = Puma::Const::PUMA_VERSION.split(".").first.to_i
    refute_operator major, :>=, 9,
      "rack.after_reply was deprecated for removal in Puma v9 — remove it, its deprecation warning, " \
      "and RACK-ENV-RACK-PREFIX-RESERVED from test/rack_proof/expected_failures.txt"
  end

  def test_puma_mark_as_io_bound_is_callable
    config = <<~'RUBY'
      date_header false
      app do |env|
        env["puma.mark_as_io_bound"].call
        [200, { "x-header" => "Works" }, ["OK"]]
      end
    RUBY

    with_puma_server(config: config) do |server|
      response = server.request("GET /test HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, response.status
      assert_equal "OK", response.body
    end
  end

  def test_rack_body_proxy_closes_and_computes_content_length
    config = <<~'RUBY'
      $stdout.sync = true
      require "rack/body_proxy"
      date_header false
      app do |_env|
        parts = %w[0123456789 0123456789 0123456789 0123456789]
        body = Rack::BodyProxy.new(parts) { $stdout.puts("BODY_PROXY_CLOSED") }
        [200, { "x-header" => "Works" }, body]
      end
    RUBY

    with_puma_server(config: config) do |server|
      response = server.request("GET /test HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, response.status
      assert_equal "40", response.header("content-length")
      assert_equal "0123456789" * 4, response.body
      assert server.wait_for_stdout("BODY_PROXY_CLOSED", timeout: 5)
    end
  end

  def test_rack_common_logger_and_chunked_streaming_bodies
    chunk_str = STR_1KB
    rackup_source = <<~RUBY
      $stdout.sync = true
      require "rack/common_logger"
      #{"require 'rack/chunked'" if Rack.release.start_with?("3.0")}

      STR_1KB = #{chunk_str.inspect}

      use Rack::CommonLogger, $stdout

      inner = lambda do |env|
        case env["PATH_INFO"]
        when "/enum"
          [200, { "content-type" => "text/plain; charset=utf-8" }, Array.new(10, STR_1KB).to_enum]
        when "/chunked1"
          [200, { "content-type" => "text/plain; charset=utf-8" }, [STR_1KB]]
        when "/chunked10"
          [200, { "content-type" => "text/plain; charset=utf-8" }, Array.new(10, STR_1KB)]
        else
          [200, { "content-type" => "text/plain" }, ["Hello"]]
        end
      end

      if Rack.release < "3.1"
        map("/chunked1") do
          use Rack::Chunked
          run ->(_env) { [200, { "content-type" => "text/plain; charset=utf-8" }, [STR_1KB]] }
        end
        map("/chunked10") do
          use Rack::Chunked
          run ->(_env) { [200, { "content-type" => "text/plain; charset=utf-8" }, Array.new(10, STR_1KB)] }
        end
      end
      map("/") { run inner }
    RUBY

    with_puma_server(rackup_source: rackup_source) do |server|
      enum_resp = server.request("GET /enum HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "chunked", enum_resp.header("transfer-encoding")
      assert_equal (STR_1KB * 10).b, enum_resp.decoded_body

      if Rack.release < "3.1"
        c1 = server.request("GET /chunked1 HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal "chunked", c1.header("transfer-encoding")
        assert_equal STR_1KB.b, c1.decoded_body

        c10 = server.request("GET /chunked10 HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal "chunked", c10.header("transfer-encoding")
        assert_equal (STR_1KB * 10).b, c10.decoded_body
      end

      assert server.wait_for_stdout(%r{GET /enum HTTP/1\.1}, timeout: 5)
    end
  end

  def test_version_header_and_nil_rack_input_on_empty_body
    config = <<~'RUBY'
      require "rack"
      date_header false
      app do |env|
        [200, {}, [env["HTTP_VERSION"].to_s]]
      end
    RUBY

    with_puma_server(config: config) do |server|
      response = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nversion: version\r\nConnection: close\r\n\r\n")
      expected = Gem::Version.new(Rack.release) < Gem::Version.new("3.1.0") ? "HTTP/1.1" : "version"
      assert_equal expected, response.body
    end

    return if Gem::Version.new(Rack.release) < Gem::Version.new("3.1.0")

    nil_input_config = <<~'RUBY'
      date_header false
      nil_rack_input_on_empty_body true
      app do |env|
        has_input = env.key?("rack.input")
        body = has_input ? env["rack.input"].read : ""
        [200, {}, ["has_input=#{has_input} body=#{body}"]]
      end
    RUBY

    with_puma_server(config: nil_input_config) do |server|
      get_resp = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "has_input=false body=", get_resp.body

      post_resp = server.request(
        "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello"
      )
      assert_equal "has_input=true body=hello", post_resp.body
    end
  end
end
