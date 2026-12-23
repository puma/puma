# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"

# Black-box end-to-end tests for HTTP response status lines, header validation,
# sanitization, lowercase wire formatting, and Date header emission.
class TestResponseHeader < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  def test_integer_header_key_returns_error
    config = <<~RUBY
      date_header false
      app { |_env| [200, { 1 => "Boo" }, []] }
    RUBY

    with_puma_server(config: config) do |server|
      response = server.request("GET / HTTP/1.0\r\n\r\n")

      assert_equal 500, response.status
      assert_includes response.body, "Puma caught this error"
      assert_lowercase_wire_headers response
    end
  end

  def test_nil_headers_hash_returns_error
    config = <<~RUBY
      date_header false
      app { |_env| [200, nil, []] }
    RUBY

    with_puma_server(config: config) do |server|
      response = server.request("GET / HTTP/1.0\r\n\r\n")

      assert_equal 500, response.status
      assert_includes response.body, "Puma caught this error"
      assert_lowercase_wire_headers response
    end
  end

  def test_integer_header_value_is_serialized_as_string
    config = <<~RUBY
      date_header false
      app { |_env| [200, { "Content-Length" => 500 }, []] }
    RUBY

    with_puma_server(config: config) do |server|
      response = server.request("GET / HTTP/1.0\r\n\r\n")

      assert_equal "HTTP/1.0 200 OK", response.status_line
      assert_equal ["content-length: 500"], response.header_lines
      assert_lowercase_wire_headers response
    end
  end

  def test_status_and_rack_prefixed_headers_are_ignored_while_similar_names_are_preserved
    config = <<~RUBY
      date_header false
      app do |env|
        case env["PATH_INFO"]
        when "/status"
          [200, { "Status" => "500" }, ["hello"]]
        when "/teapot-status"
          [200, { "teapot-status" => "Boiling" }, []]
        when "/rack"
          [200, { "rack.command_to_server_only" => "work" }, ["hello"]]
        when "/racket"
          [200, { "Racket" => "Bouncy" }, []]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      status_resp = server.request("GET /status HTTP/1.0\r\n\r\n")
      assert_equal 200, status_resp.status
      assert_nil status_resp.header("status")

      teapot_resp = server.request("GET /teapot-status HTTP/1.0\r\n\r\n")
      assert_equal "HTTP/1.0 200 OK\r\nteapot-status: Boiling\r\ncontent-length: 0\r\n\r\n", teapot_resp.raw

      rack_resp = server.request("GET /rack HTTP/1.0\r\n\r\n")
      assert_nil rack_resp.header("rack.command_to_server_only")

      racket_resp = server.request("GET /racket HTTP/1.0\r\n\r\n")
      assert_equal "HTTP/1.0 200 OK\r\nracket: Bouncy\r\ncontent-length: 0\r\n\r\n", racket_resp.raw
    end
  end

  def test_illegal_characters_in_header_keys_and_values_are_ignored
    config = <<~'RUBY'
      date_header false
      early_hints true
      app do |env|
        case env["PATH_INFO"]
        when "/bad-key"
          [200, { "\"F\u0000o\u0025(@o}" => "Boo" }, ["hello"]]
        when "/bad-key-early-hints"
          env["rack.early_hints"].call("\"F\u0000o\u0025(@o}" => "Boo")
          [200, {}, ["Hello"]]
        when "/bad-value"
          [200, { "X-header" => "First \000Lin\037e" }, ["hello"]]
        when "/bad-value-early-hints"
          env["rack.early_hints"].call("X-header" => "First \000Lin\037e")
          [200, {}, ["Hello"]]
        when "/bad-cl"
          [200, { "Content-Length" => "\037" }, ["hello"]]
        when "/bad-multiline-value"
          [200, { "X-header" => "First\000 line\nSecond Lin\037e" }, ["Hello"]]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      bad_key = server.request("GET /bad-key HTTP/1.0\r\n\r\n")
      refute_includes bad_key.raw, "Boo"

      bad_key_eh = server.request("GET /bad-key-early-hints HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, bad_key_eh.status
      refute_includes bad_key_eh.raw, "103 Early Hints"
      refute_includes bad_key_eh.raw, "Boo"

      bad_val = server.request("GET /bad-value HTTP/1.0\r\n\r\n")
      refute_includes bad_val.raw, "First \000Lin\037e"

      bad_val_eh = server.request("GET /bad-value-early-hints HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, bad_val_eh.status
      refute_includes bad_val_eh.raw, "103 Early Hints"
      refute_includes bad_val_eh.raw, "First \000Lin\037e"

      bad_cl = server.request("GET /bad-cl HTTP/1.0\r\n\r\n")
      refute_includes bad_cl.raw, "\037"
      assert_equal "5", bad_cl.header("content-length")

      bad_multi = server.request("GET /bad-multiline-value HTTP/1.0\r\n\r\n")
      refute_includes bad_multi.raw, "First\000 line"
      refute_includes bad_multi.raw, "Second Lin\037e"
    end
  end

  def test_array_single_line_multiline_and_empty_header_values
    config = <<~RUBY
      date_header false
      app do |_env|
        headers = {
          "set-cookie" => ["z=1", "a=2"],
          "x-custom-single" => "single-value",
          "x-custom-multi" => "val1\\nval2",
          "x-custom-empty" => ""
        }
        [200, headers, ["Hello"]]
      end
    RUBY

    with_puma_server(config: config) do |server|
      response = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")

      assert_equal ["z=1", "a=2"], response.header_values("set-cookie")
      assert_equal "single-value", response.header("x-custom-single")
      assert_equal ["val1", "val2"], response.header_values("x-custom-multi")
      assert_includes response.raw, "x-custom-empty: \r\n"
      assert_equal "Hello", response.body
      assert_lowercase_wire_headers response
    end
  end

  def test_array_and_malformed_content_length_headers
    config = <<~RUBY
      date_header false
      BAD_CL_VALUES = {
        "alpha" => "2abc",
        "neg" => "-5",
        "plus" => "+5",
        "empty" => "",
        "array-bad" => ["2abc"],
        "neg-int" => -1
      }
      app do |env|
        if env["PATH_INFO"] == "/array-valid"
          [200, { "content-type" => "text/plain", "content-length" => ["5"] }, ["hello"]]
        else
          bad_cl = BAD_CL_VALUES.fetch(env["PATH_INFO"].delete_prefix("/"))
          [200, { "content-type" => "text/plain", "content-length" => bad_cl }, ["hello"]]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      valid = server.request("GET /array-valid HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, valid.status
      assert_equal "5", valid.header("content-length")
      assert_equal "hello", valid.body

      %w[alpha neg plus empty array-bad neg-int].each do |key|
        resp = server.request("GET /#{key} HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal 200, resp.status, "failed for #{key}"
        assert_equal "5", resp.header("content-length"), "failed for #{key}"
        assert_equal "hello", resp.body, "failed for #{key}"
      end
    end
  end

  def test_status_codes_with_no_entity_body_semantics
    config = <<~RUBY
      date_header false
      app do |env|
        case env["PATH_INFO"]
        when "/204"
          [204, { "x-note" => "empty" }, []]
        when "/205-cl"
          [205, { "content-length" => "5" }, ["hello"]]
        when "/205-te"
          [205, { "transfer-encoding" => "chunked" }, ["hello"]]
        when "/304-empty"
          [304, {}, []]
        when "/304-cl"
          [304, { "content-length" => "42" }, []]
        when "/101-no-hijack"
          [101, { "connection" => "upgrade", "upgrade" => "custom", "content-length" => "5" }, ["hello"]]
        when "/head-with-body"
          [200, { "content-type" => "text/plain" }, ["hello world"]]
        when "/head-with-cl"
          [200, { "content-length" => "123", "content-type" => "text/plain" }, []]
        when "/102"
          [102, {}, []]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      r204 = server.request("GET /204 HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "HTTP/1.1 204 No Content", r204.status_line
      assert_nil r204.header("content-length")
      assert_nil r204.header("transfer-encoding")
      assert_equal "", r204.body

      r205_cl = server.request("GET /205-cl HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "HTTP/1.1 205 Reset Content", r205_cl.status_line
      assert_equal "0", r205_cl.header("content-length")
      assert_equal "", r205_cl.body

      r205_te = server.request("GET /205-te HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "HTTP/1.1 205 Reset Content", r205_te.status_line
      assert_equal "0", r205_te.header("content-length")
      assert_nil r205_te.header("transfer-encoding")
      assert_equal "", r205_te.body

      r304_empty = server.request("GET /304-empty HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "HTTP/1.1 304 Not Modified", r304_empty.status_line
      assert_nil r304_empty.header("content-length")
      assert_equal "", r304_empty.body

      r304_cl = server.request("GET /304-cl HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "HTTP/1.1 304 Not Modified", r304_cl.status_line
      assert_equal "42", r304_cl.header("content-length")
      assert_equal "", r304_cl.body

      r101 = server.request(
        "GET /101-no-hijack HTTP/1.1\r\nHost: test.com\r\nConnection: upgrade\r\nUpgrade: custom\r\n\r\n"
      )
      assert_equal "HTTP/1.1 101 Switching Protocols", r101.status_line
      assert_nil r101.header("content-length")
      assert_equal "", r101.body

      head_body = server.request(
        "HEAD /head-with-body HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
        head_request: true
      )
      assert_equal 200, head_body.status
      assert_equal "11", head_body.header("content-length")
      assert_equal "", head_body.body

      head_cl = server.request(
        "HEAD /head-with-cl HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n",
        head_request: true
      )
      assert_equal 200, head_cl.status
      assert_equal "123", head_cl.header("content-length")
      assert_equal "", head_cl.body

      r102 = server.request("GET /102 HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 102, r102.status
      assert_nil r102.header("content-length")
      assert_nil r102.header("transfer-encoding")
    end
  end

  def test_custom_http_status_codes_on_http10_and_http11
    config = <<~RUBY
      date_header false
      app { |_env| [449, {}, ["retry"]] }
    RUBY

    with_puma_server(config: config) do |server|
      r10 = server.request("GET / HTTP/1.0\r\n\r\n")
      assert_equal "HTTP/1.0 449 CUSTOM", r10.status_line
      assert_equal "retry", r10.body

      r11 = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal "HTTP/1.1 449 CUSTOM", r11.status_line
      assert_equal "retry", r11.body
    end
  end

  def test_early_hints_headers_are_lowercased_on_the_wire
    config = <<~RUBY
      date_header false
      early_hints true
      app do |env|
        env["rack.early_hints"].call("Link" => "</app.css>; rel=preload", "X-Custom-Hint" => "Val")
        [200, { "X-Final" => "Done" }, ["Hello"]]
      end
    RUBY

    with_puma_server(config: config) do |server|
      socket = server.connect
      socket.write("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")

      hint = socket.read_response
      final = socket.read_response

      assert_equal "HTTP/1.1 103 Early Hints", hint.status_line
      assert_equal ["link: </app.css>; rel=preload", "x-custom-hint: Val"], hint.header_lines
      assert_lowercase_wire_headers hint

      assert_equal "HTTP/1.1 200 OK", final.status_line
      assert_equal "Done", final.header("x-final")
      assert_nil final.header("link"), "Early hint headers must not leak onto final response"
      assert_nil final.header("x-custom-hint"), "Early hint headers must not leak onto final response"
      assert_equal "Hello", final.body
      assert_lowercase_wire_headers final
    end
  end

  def test_origin_server_date_header_semantics
    config = <<~RUBY
      app do |env|
        case env["PATH_INFO"]
        when "/default"
          [200, {}, ["ok"]]
        when "/app-date"
          [200, { "Date" => "Thu, 01 Jan 1970 00:00:00 GMT" }, ["ok"]]
        when "/1xx"
          [102, {}, []]
        end
      end
    RUBY

    with_puma_server(config: config) do |server|
      default_resp = server.request("GET /default HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 1, default_resp.header_values("date").size
      assert_match(/\A[A-Z][a-z]{2}, \d{2} [A-Z][a-z]{2} \d{4} \d{2}:\d{2}:\d{2} GMT\z/, default_resp.header("date"))
      assert_lowercase_wire_headers default_resp

      app_date_resp = server.request("GET /app-date HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal ["Thu, 01 Jan 1970 00:00:00 GMT"], app_date_resp.header_values("date")

      interim_resp = server.request("GET /1xx HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_empty interim_resp.header_values("date")
    end
  end

  def test_invalid_response_status_returns_500
    config = <<~RUBY
      date_header false
      app { |_env| ["not-an-integer", {}, ["oops"]] }
    RUBY

    with_puma_server(config: config) do |server|
      response = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")

      assert_equal 500, response.status
      assert_lowercase_wire_headers response
    end
  end
end
