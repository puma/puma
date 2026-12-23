# frozen_string_literal: true

require_relative "helper"

require 'puma/client'

# this file tests both valid and invalid requests using only `Puma::Client'.
# It cannot test behavior with multiple requests, for that, see
# `test_request_invalid_multiple.rb`

class TestRequestBase < PumaTest

  include Puma::Const

  PEER_ADDR = -> () { ["AF_INET", 80, "127.0.0.1", "127.0.0.1"] }

  GET_PREFIX = "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n"
  CHUNKED = "1\r\nH\r\n4\r\nello\r\n5\r\nWorld\r\n0\r\n\r\n"

  HTTP_METHODS = SUPPORTED_HTTP_METHODS.sort.product([nil]).to_h.freeze

  USE_IO_PIPE = Puma::IS_OSX && !Puma::IS_MRI

  def create_client(request, peer_addr: PEER_ADDR, &blk)
    env = {}
    if Puma::IS_WINDOWS
      @rd, @wr = Socket.pair Socket::AF_INET, Socket::SOCK_STREAM, 0
    elsif USE_IO_PIPE
      @rd, @wr = IO.pipe
    else
      @rd, @wr = UNIXSocket.pair
    end

    @rd.define_singleton_method :peeraddr, peer_addr

    @client = Puma::Client.new @rd, env
    @client.supported_http_methods = HTTP_METHODS
    @parser = @client.instance_variable_get :@parser

    yield @client if blk

    written = 0
    i_limit = 64 * 1024
    size = request.bytesize
    while written < size
      written += @wr.syswrite(request.byteslice written, i_limit)
      @wr&.close if written == size
      break if @client.try_to_finish
    end
  end

  def assert_invalid(req, msg, err: Puma::HttpParserError, status: nil, start_with: false, &blk)
    error = assert_raises(err) { create_client req, &blk }

    if start_with
      assert_start_with error.message, msg
    else
      assert_equal msg, error.message
    end
    assert_equal 'close', @client.env[HTTP_CONNECTION],
      "env['HTTP_CONNECTION'] should be set to 'close'"
    if status
      assert_equal(status, @client.error_status_code)
      if status == 413
        assert @client.http_content_length_limit_exceeded
      end
    end
  end

  def teardown
    @wr&.close
    @rd&.close
    @parser = nil
    @client = nil
  end
end

# Tests request start line, which sets `env` values for:
#
# * HTTP_CONNECTION
# * QUERY_STRING
# * REQUEST_METHOD
# * REQUEST_PATH
# * REQUEST_URI
# * SERVER_PROTOCOL
#
class TestRequestLineValid < TestRequestBase

  def test_method
    create_client "GET /?a=1 HTTP/1.1\r\nHost: test.com\r\n\r\n"

    assert_equal 'GET', @client.env[REQUEST_METHOD]
  end

  def test_query_method
    create_client "QUERY / HTTP/1.1\r\nHost: test.com\r\n\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}"

    assert_equal 'QUERY', @client.env[REQUEST_METHOD]
  end

  def test_path_plain
    create_client "GET /puma/request HTTP/1.1\r\nHost: test.com\r\n\r\n"

    assert_equal '/puma/request', @client.env[REQUEST_PATH]
  end

  def test_path_with_query
    create_client "GET /puma/request?query=books&sort=price&order=asc HTTP/1.1\r\nHost: test.com\r\n\r\n"

    assert_equal '/puma/request', @client.env[REQUEST_PATH]
  end

  def test_query
    create_client "GET /puma/request?query=books&sort=price&order=asc HTTP/1.1\r\nHost: test.com\r\n\r\n"

    assert_equal 'query=books&sort=price&order=asc', @client.env[QUERY_STRING]
  end

  def test_uri
    create_client "GET /puma/request?query=books&sort=price&order=asc HTTP/1.1\r\nHost: test.com\r\n\r\n"

    assert_equal '/puma/request?query=books&sort=price&order=asc', @client.env[REQUEST_URI]
  end

  def test_PROTOCOL_1_0
    create_client "GET /puma/request?query=books&sort=price&order=asc HTTP/1.0\r\n\r\n"

    assert_equal 'HTTP/1.0', @client.env[SERVER_PROTOCOL]
  end

  def test_PROTOCOL_1_1
    create_client "GET /puma/request?query=books&sort=price&order=asc HTTP/1.1\r\nHost: test.com\r\n\r\n"

    assert_equal 'HTTP/1.1', @client.env[SERVER_PROTOCOL]
  end

end

# Tests request start line, which sets `env` values for:
#
# * HTTP_CONNECTION
# * QUERY_STRING
# * REQUEST_METHOD
# * REQUEST_PATH
# * REQUEST_URI
# * SERVER_PROTOCOL
#
class TestRequestLineInvalid < TestRequestBase

  # An ssl request will probably be scrambled
  def test_maybe_ssl
    assert_invalid "a_}{n",
      "Invalid HTTP format, parsing fails. Are you trying to open an SSL connection to a non-SSL Puma?"
  end

  def test_no_request_line
    assert_invalid "\r\n\r\n",
      "Invalid HTTP format, parsing fails. Are you trying to open an SSL connection to a non-SSL Puma?"
  end

  def test_no_request_line_with_body
    assert_invalid "\r\n\r\nfoo",
      "Invalid HTTP format, parsing fails. Are you trying to open an SSL connection to a non-SSL Puma?"
  end

  def test_method_lower_case
    assert_invalid "GEt /?a=1 HTTP/1.1\r\nHost: test.com\r\n\r\n",
      "Invalid HTTP format, parsing fails. Bad method GEt"
  end

  def test_method_non_standard
    assert_invalid "PUMA /?a=1 HTTP/1.1\r\nHost: test.com\r\n\r\n",
      "PUMA method is not supported",
      err: Puma::HttpParserError501
  end

  def test_method_user_not_allowed
    assert_invalid("POST /?a=1 HTTP/1.1\r\nHost: test.com\r\n\r\n",
      "POST method is not supported",
      err: Puma::HttpParserError501) { |c| c.supported_http_methods =
        {'HEAD' => nil, 'GET' => nil}
      }
  end

  def test_path_non_printable
    assert_invalid "GET /\e?a=1 HTTP/1.1\r\nHost: test.com\r\n\r\n",
      "Invalid HTTP format, parsing fails. Bad path /\e"
  end

  def test_path_fragment
    assert_invalid "GET /admin#x HTTP/1.1\r\nHost: test.com\r\n\r\n",
      "Invalid HTTP format, parsing fails. Bad path /admin#x"
  end

  def test_query_non_printable
    assert_invalid "GET /?a=\e1 HTTP/1.1\r\nHost: test.com\r\n\r\n",
      "Invalid HTTP format, parsing fails. Bad query a=\e1"
  end

  def test_protocol_prefix_lower_case
    assert_invalid "GET /test?a=1 http/1.1\r\n\r\n",
      "Invalid HTTP format, parsing fails. Bad protocol http/1.1"
  end

  def test_protocol_suffix
    assert_invalid "GET /test?a=1 HTTP/1.a\r\n\r\n",
      "Invalid HTTP format, parsing fails. Bad protocol HTTP/1.a"
  end
end

# Tests limits set in `ext/puma_http11/puma_http11.c`
class TestRequestOversizeItem < TestRequestBase

  # limit is 256
  def test_header_name
    request = "GET /test1 HTTP/1.1\r\nHost: test.com\r\n#{'a' * 257}: val\r\n\r\n"

    msg = Puma::IS_JRUBY ?
      "HTTP element FIELD_NAME is longer than the 256 allowed length." :
      "HTTP element FIELD_NAME is longer than the 256 allowed length (was 257)"

    assert_invalid request, msg
  end

  # limit is 80 * 1024
  def test_header_value
    request = "GET /test1 HTTP/1.1\r\nHost: test.com\r\ntest: #{'a' * (80 * 1_024 + 1)}\r\n\r\n"

    msg = Puma::IS_JRUBY ?
      "HTTP element FIELD_VALUE is longer than the 81920 allowed length." :
      "HTTP element FIELD_VALUE is longer than the 80 * 1024 allowed length (was 81921)"

    assert_invalid request, msg
  end

  # limit is (80 + 32) * 1024
  def test_headers
    hdrs = "#{'a' * 256}: #{'a' * (2048 - 256)}\r\n" * 56

    msg = Puma::IS_JRUBY ?
      "HTTP element HEADER is longer than the 114688 allowed length." :
      "HTTP element HEADER is longer than the (1024 * (80 + 32)) allowed length ("

    assert_invalid "GET / HTTP/1.1\r\nHost: test.com\r\n#{hdrs}\r\n", msg, start_with: true
  end

  # limit is 10 * 1024
  def test_query_string
    request = "GET /?#{'a' * (5 * 1024)}=#{'b' * (5 * 1024)} HTTP/1.1\r\nHost: test.com\r\n\r\n"

    msg = Puma::IS_JRUBY ?
      "HTTP element QUERY_STRING is longer than the 10240 allowed length." :
      "HTTP element QUERY_STRING is longer than the (1024 * 10) allowed length (was 10241)"

    assert_invalid request, msg, status: 414
  end

  def test_absolute_form_query_string
    msg = Puma::IS_JRUBY ?
      "HTTP element QUERY_STRING is longer than the 10240 allowed length." :
      "HTTP element QUERY_STRING is longer than the (1024 * 10) allowed length (was 10241)"

    [
      "GET http://test.com/p?#{'a' * (5 * 1024)}=#{'b' * (5 * 1024)} HTTP/1.1\r\nHost: test.com\r\n\r\n",
      "GET http://test.com?#{'a' * (5 * 1024)}=#{'b' * (5 * 1024)} HTTP/1.1\r\nHost: test.com\r\n\r\n",
    ].each do |request|
      assert_invalid request, msg, status: 414
    end
  end

  # limit is 8 * 1024
  def test_request_path
    msg = Puma::IS_JRUBY ?
      "HTTP element REQUEST_PATH is longer than the 8192 allowed length." :
      "HTTP element REQUEST_PATH is longer than the (8192) allowed length (was 8193)"

    assert_invalid "GET /#{'a' * (8 * 1024)} HTTP/1.1\r\nHost: test.com\r\n\r\n", msg, status: 414
  end

  def test_absolute_form_request_path
    msg = Puma::IS_JRUBY ?
      "HTTP element REQUEST_PATH is longer than the 8192 allowed length." :
      "HTTP element REQUEST_PATH is longer than the (8192) allowed length (was 8193)"

    assert_invalid "GET http://test.com/#{'a' * (8 * 1024)} HTTP/1.1\r\nHost: test.com\r\n\r\n", msg, status: 414
  end

  def test_absolute_form_within_limits
    create_client "GET http://test.com/#{'a' * (8 * 1024 - 1)} HTTP/1.1\r\nHost: test.com\r\n\r\n"
    assert_equal 8 * 1024, @client.env['PATH_INFO'].bytesize

    create_client "GET http://test.com/p?#{'a' * (10 * 1024)} HTTP/1.1\r\nHost: test.com\r\n\r\n"
    assert_equal '/p', @client.env['PATH_INFO']
    assert_equal 10 * 1024, @client.env['QUERY_STRING'].bytesize
  end

  # limit is 12 * 1024
  def test_request_uri
    request = "GET /#{'a' * 6 * 1024}?#{'a' * 3 * 1024}=#{'a' * 3 * 1024} HTTP/1.1\r\nHost: test.com\r\n\r\n"

    msg = Puma::IS_JRUBY ?
      "HTTP element REQUEST_URI is longer than the 12288 allowed length." :
      "HTTP element REQUEST_URI is longer than the (1024 * 12) allowed length (was 12291)"

    assert_invalid request, msg, status: 414
  end

  def test_content_length_exceeded
    long_string = 'a' * 200_000

    request = "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: Keep-Alive\r\nContent-Length: #{long_string.bytesize}\r\n\r\n" \
      "#{long_string}"

    msg = 'Payload Too Large'

    assert_invalid(request, msg, status: 413) { |client| client.http_content_length_limit = 65 * 1_024 }
  end

  def test_content_length_exceeded_chunked
    chunk_length = 20_000
    chunk_part_qty = 10

    long_string = 'a' * chunk_length
    long_string_part = "#{long_string.bytesize.to_s 16}\r\n#{long_string}\r\n"
    long_chunked = "#{long_string_part * chunk_part_qty}0\r\n\r\n"

    request = "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: Keep-Alive\r\n" \
      "Transfer-Encoding: chunked\r\n\r\n#{long_chunked}"

    msg = 'Payload Too Large'

    assert_invalid(request, msg, status: 413) { |client| client.http_content_length_limit = 65 * 1_024 }
  end
end

# Tests requests that require special handling of headers
class TestRequestHeadersValid < TestRequestBase

  def test_content
    create_client "GET / HTTP/1.1\r\nHost: test.com\r\nContent-Length: 11\r\n\r\nHello World"

    assert_instance_of Float, @client.env['puma.request_body_wait']
    assert_equal '11', @client.env[CONTENT_LENGTH]
    refute_operator @client.env, :key?, PUMA_UNDERSCORE_HEADERS
    assert_equal 'Hello World', @client.env['rack.input'].read
  end

  def test_chunked_size_with_leading_zeros
    create_client "#{GET_PREFIX}Transfer-Encoding: chunked\r\n\r\n" \
      "0000000000000001;foo=bar\r\nA\r\n0000000000000000\r\n\r\n"

    assert_equal '1', @client.env[CONTENT_LENGTH]
    assert_equal 'A', @client.env['rack.input'].read
  end

  def test_padded_chunk_header_at_size_limit
    size = '1'.rjust(Puma::Client::MAX_CHUNK_HEADER_SIZE - 2, '0')
    create_client "#{GET_PREFIX}Transfer-Encoding: chunked\r\n\r\n#{size}\r\nA\r\n0\r\n\r\n"

    assert_equal 'A', @client.env['rack.input'].read
  end

  def test_content_chunked
    request = request = <<~REQ.gsub("\n", "\r\n")
      GET / HTTP/1.1
      Host: test.com
      Transfer-Encoding: chunked

      11
      Transfer-Encoding
      9
      Puma Test
      11
      Transfer-Encoding
      0

    REQ

    create_client request

    assert_instance_of Float, @client.env['puma.request_body_wait']
    refute_operator @client.env, :key?, TRANSFER_ENCODING2
    assert_equal '43', @client.env[CONTENT_LENGTH]
    assert_equal 'Transfer-EncodingPuma TestTransfer-Encoding', @client.env['rack.input'].read
  end

  def test_chunked_all_256_bytes_in_one_byte_chunks
    expected = (0..255).map(&:chr).join.b
    body = expected.bytes.map { |b| "1\r\n#{b.chr}\r\n".b }.join << "0\r\n\r\n"

    create_client "#{GET_PREFIX}Transfer-Encoding: chunked\r\n\r\n".b << body

    assert_equal '256', @client.env[CONTENT_LENGTH]
    assert_equal expected, @client.env['rack.input'].read.b
  end

  def test_chunked_one_byte_runs_clean_and_framing_bytes
    clean_large = ('A' * 1200).b
    framing = ("1\r\n" * 40).b
    clean_small = ('Z' * 10).b
    expected = clean_large + framing + clean_small

    body = (+"").b
    expected.each_byte { |b| body << "1\r\n" << b << "\r\n" }
    body << "0\r\n\r\n"

    create_client "#{GET_PREFIX}Transfer-Encoding: chunked\r\n\r\n".b << body

    assert_equal expected.bytesize.to_s, @client.env[CONTENT_LENGTH]
    assert_equal expected, @client.env['rack.input'].read.b
  end

  def test_chunked_mixed_and_padded_small_chunks
    body = "1\r\na\r\n2\r\nbc\r\n0003\r\ndef\r\n00001\r\ng\r\n" \
           "1\r\nh\r\n1\r\ni\r\n400\r\n#{'X' * 1024}\r\n0\r\n\r\n"
    expected = "abcdefghi#{'X' * 1024}"

    create_client "#{GET_PREFIX}Transfer-Encoding: chunked\r\n\r\n#{body}"

    assert_equal expected.bytesize.to_s, @client.env[CONTENT_LENGTH]
    assert_equal expected, @client.env['rack.input'].read
  end

  def test_chunked_excess_cr_credited_across_fast_paths
    # 1-byte run (20 bytes) + small chunks (10 bytes) credit -30 to @excess_cr
    # so 5 extensions of 3280 bytes (total 16400 >= MAX_CHUNK_EXCESS=16384) stay under limit.
    ext = ";a=#{'x' * 3277}"
    body = ("1\r\nX\r\n" * 20) + ("2\r\nYY\r\n" * 5) + ("1#{ext}\r\nZ\r\n" * 5) + "0\r\n\r\n"

    create_client "#{GET_PREFIX}Transfer-Encoding: chunked\r\n\r\n#{body}"

    assert_equal '35', @client.env[CONTENT_LENGTH]
    assert_equal "#{'X' * 20}#{'Y' * 10}#{'Z' * 5}", @client.env['rack.input'].read
  end

  # if a header with an underscore exists, and is a singular key,  accept it
  def test_underscore_single
    request = "GET / HTTP/1.1\r\nHost: test.com\r\n" \
      "x_forwarded_for: 1.1.1.1\r\n" \
      "Content-Length: 11\r\n\r\nHello World"

    create_client request

    assert_equal "1.1.1.1", @client.env['HTTP_X_FORWARDED_FOR']
    assert_equal ["X_FORWARDED_FOR"], @client.env[PUMA_UNDERSCORE_HEADERS]
  end

  def test_underscore_single_disallowed
    request = "GET / HTTP/1.1\r\nHost: test.com\r\n" \
      "x_forwarded_for: 1.1.1.1\r\n" \
      "Content-Length: 11\r\n\r\nHello World"

    create_client(request) { |client| client.allow_underscore_headers = false }

    refute_operator @client.env, :key?, 'HTTP_X_FORWARDED_FOR'
    assert_equal ["X_FORWARDED_FOR"], @client.env[PUMA_UNDERSCORE_HEADERS]
  end

  def test_underscore_content_type_not_mapped_to_http_content_type
    request = "GET / HTTP/1.1\r\nHost: test.com\r\n" \
      "Content_Type: application/json\r\n\r\n"

    create_client request

    refute_operator @client.env, :key?, 'HTTP_CONTENT_TYPE'
    refute_operator @client.env, :key?, 'HTTP_CONTENT,TYPE'
    refute_operator @client.env, :key?, 'CONTENT_TYPE'
    assert_equal ["CONTENT_TYPE"], @client.env[PUMA_UNDERSCORE_HEADERS]
  end

  def test_underscore_header_1
    request = <<~REQ.gsub("\n", "\r\n").rstrip
      GET / HTTP/1.1
      Host: test.com
      x-forwarded_for: 2.2.2.2
      x-forwarded-for: 1.1.1.1
      Content-Length: 11

      Hello World
    REQ

    create_client request

    assert_equal "1.1.1.1", @client.env['HTTP_X_FORWARDED_FOR']
    assert_equal ["X-FORWARDED_FOR"], @client.env[PUMA_UNDERSCORE_HEADERS]
    assert_equal "Hello World", @client.body.string
  end

  def test_underscore_collision_disallowed
    request = <<~REQ.gsub("\n", "\r\n").rstrip
      GET / HTTP/1.1
      Host: test.com
      x-forwarded-for: 1.1.1.1
      x_forwarded_for: 2.2.2.2
      Content-Length: 11

      Hello World
    REQ

    create_client(request) { |client| client.allow_underscore_headers = false }

    assert_equal "1.1.1.1", @client.env['HTTP_X_FORWARDED_FOR']
    assert_equal ["X_FORWARDED_FOR"], @client.env[PUMA_UNDERSCORE_HEADERS]
    assert_equal "Hello World", @client.body.string
  end

  def test_underscore_header_2
    hdrs = [
      "X-FORWARDED-FOR: 1.1.1.1",  # proper
      "X-FORWARDED-FOR: 2.2.2.2",  # proper
      "X_FORWARDED-FOR: 3.3.3.3",  # invalid, contains underscore
      "Content-Length: 5",
    ].join "\r\n"

    create_client "#{GET_PREFIX}#{hdrs}\r\n\r\nHello\r\n\r\n"

    assert_equal "1.1.1.1, 2.2.2.2", @client.env['HTTP_X_FORWARDED_FOR']
    assert_equal ["X_FORWARDED-FOR"], @client.env[PUMA_UNDERSCORE_HEADERS]
    assert_equal "Hello", @client.body.string
  end

  def test_underscore_header_3
    hdrs = [
      "X_FORWARDED-FOR: 3.3.3.3",  # invalid, contains underscore
      "X-FORWARDED-FOR: 2.2.2.2",  # proper
      "X-FORWARDED-FOR: 1.1.1.1",  # proper
      "Content-Length: 5",
    ].join "\r\n"

    create_client "#{GET_PREFIX}#{hdrs}\r\n\r\nHello\r\n\r\n"

    assert_equal "2.2.2.2, 1.1.1.1", @client.env['HTTP_X_FORWARDED_FOR']
    assert_equal ["X_FORWARDED-FOR"], @client.env[PUMA_UNDERSCORE_HEADERS]
    assert_equal "Hello", @client.body.string
  end

  def test_default_port
    request = <<~REQ.gsub("\n", "\r\n")
      GET / HTTP/1.0
      Host: example.com

    REQ

    create_client request

    assert_equal 'example.com', @client.env[SERVER_NAME]
    assert_equal '80', @client.env[SERVER_PORT]
    assert_instance_of Puma::NullIO, @client.body
  end

  def test_hostname_and_port
    request = <<~REQ.gsub("\n", "\r\n")
      GET / HTTP/1.0
      Host: example.com:456

    REQ

    create_client request

    assert_equal 'example.com', @client.env[SERVER_NAME]
    assert_equal '456', @client.env[SERVER_PORT]
    assert_instance_of Puma::NullIO, @client.body
  end

  def test_host_header_missing_http10
    create_client "GET / HTTP/1.0\r\n\r\n"

    assert_equal 'localhost', @client.env[SERVER_NAME]
    assert_equal '80', @client.env[SERVER_PORT]
  end

  def test_host_header_empty_http10
    create_client "GET / HTTP/1.0\r\nHost:\r\n\r\n"

    assert_equal '', @client.env[SERVER_NAME]
    assert_equal '80', @client.env[SERVER_PORT]
  end

  def test_host_header_whitespace_http10
    create_client "GET / HTTP/1.0\r\nHost: \r\n\r\n"

    assert_equal '', @client.env[SERVER_NAME]
    assert_equal '80', @client.env[SERVER_PORT]
  end

  # An empty Host is valid when the target URI has no authority (RFC 9112 §3.2),
  # e.g. requests over a unix socket
  def test_host_header_empty_http11
    create_client "GET / HTTP/1.1\r\nHost:\r\n\r\n"

    assert_equal '', @client.env[HTTP_HOST]
    assert_equal '', @client.env[SERVER_NAME]
    assert_equal '80', @client.env[SERVER_PORT]
  end

  # Surrounding whitespace is not part of the field value, so this is also empty
  def test_host_header_whitespace_http11
    create_client "GET / HTTP/1.1\r\nHost: \r\n\r\n"

    assert_equal '', @client.env[HTTP_HOST]
    assert_equal '', @client.env[SERVER_NAME]
    assert_equal '80', @client.env[SERVER_PORT]
  end

  def test_absolute_form_overrides_host_header
    create_client "GET http://target.example:8080/a/b?c=d HTTP/1.1\r\nHost: other.example\r\n\r\n"
    assert_equal "target.example:8080", @client.env['HTTP_HOST']
    assert_equal "target.example", @client.env['SERVER_NAME']
    assert_equal "8080", @client.env['SERVER_PORT']
    assert_equal "/a/b", @client.env['PATH_INFO']
    assert_equal "c=d", @client.env['QUERY_STRING']
  end

  def test_absolute_form_empty_path_defaults_to_slash
    create_client "GET http://example.org HTTP/1.1\r\nHost: other.example\r\n\r\n"
    assert_equal "/", @client.env['PATH_INFO']
    assert_nil @client.env['QUERY_STRING']

    create_client "GET http://example.org?a=1 HTTP/1.1\r\nHost: other.example\r\n\r\n"
    assert_equal "/", @client.env['PATH_INFO']
    assert_equal "a=1", @client.env['QUERY_STRING']
  end

  def test_host_ipv4_port
    request = <<~REQ.gsub("\n", "\r\n")
      GET / HTTP/1.0
      Host: 123.123.123.123:456

    REQ

    create_client request

    assert_equal '123.123.123.123', @client.env[SERVER_NAME]
    assert_equal '456', @client.env[SERVER_PORT]
    assert_instance_of Puma::NullIO, @client.body
  end

  def test_ipv6_port
    request = <<~REQ.gsub("\n", "\r\n")
      GET / HTTP/1.0
      Host: [::ffff:127.0.0.1]:9292

    REQ

    create_client request

    assert_equal '[::ffff:127.0.0.1]', @client.env[SERVER_NAME]
    assert_equal '9292', @client.env[SERVER_PORT]
    assert_instance_of Puma::NullIO, @client.body
  end

  def test_respect_x_forwarded_proto
    request = <<~REQ.gsub("\n", "\r\n")
      GET / HTTP/1.0
      host: example.com
      x-forwarded-proto: https,http

    REQ

    create_client request

    assert_equal '443'   , @client.default_server_port
    assert_equal '443'   , @client.env[SERVER_PORT]
    assert_equal 'https' , @client.env[RACK_URL_SCHEME]
    assert_instance_of Puma::NullIO, @client.body
  end

  def test_respect_x_forwarded_ssl_on
    request = <<~REQ.gsub("\n", "\r\n")
      GET / HTTP/1.0
      host: example.com
      x-forwarded-ssl: on

    REQ

    create_client request

    assert_equal '443'   , @client.default_server_port
    assert_equal '443'   , @client.env[SERVER_PORT]
    assert_equal 'https' , @client.env[RACK_URL_SCHEME]
    assert_instance_of Puma::NullIO, @client.body
  end

  def test_respect_x_forwarded_scheme
    request = <<~REQ.gsub("\n", "\r\n")
      GET / HTTP/1.0
      host: example.com
      x-forwarded-scheme: https

    REQ

    create_client request

    assert_equal '443'   , @client.default_server_port
    assert_equal '443'   , @client.env[SERVER_PORT]
    assert_equal 'https' , @client.env[RACK_URL_SCHEME]
    assert_instance_of Puma::NullIO, @client.body
  end
end

# Tests the headers section of the request
class TestRequestHeadersInvalid < TestRequestBase

  UNDERSCORE_FRAMING_ERROR = 'Underscores are not allowed in HTTP framing headers'

  %w[Content_Length content_length CONTENT_LENGTH Transfer_Encoding transfer_encoding TRANSFER_ENCODING].product([true, false]).each do |header, allowed|
    define_method("test_underscore_framing_#{header}_allowed_#{allowed}") do
      assert_invalid("#{GET_PREFIX}#{header}: 0\r\n\r\n", UNDERSCORE_FRAMING_ERROR, status: 400) do |client|
        client.allow_underscore_headers = allowed
      end
    end
  end

  {
    both: "Content_Length: 11\r\nTransfer_Encoding: chunked",
    transfer_encoding_list: "Transfer_Encoding: gzip \t , \t chunked",
    empty_content_length: 'Content_Length:',
    empty_transfer_encoding: 'Transfer_Encoding:',
    duplicate_content_length: "Content_Length: 0\r\nContent_Length: 11",
    duplicate_transfer_encoding: "Transfer_Encoding: chunked\r\nTransfer_Encoding: identity",
    standard_content_length_first: "Content-Length: 11\r\nContent_Length: 0",
    standard_content_length_last: "Content_Length: 0\r\nContent-Length: 11",
    standard_content_length_with_transfer_encoding: "Content-Length: 11\r\nTransfer_Encoding: chunked",
    standard_transfer_encoding_first: "Transfer-Encoding: chunked\r\nTransfer_Encoding: identity",
    standard_transfer_encoding_last: "Transfer_Encoding: identity\r\nTransfer-Encoding: chunked",
    standard_transfer_encoding_with_content_length: "Transfer-Encoding: chunked\r\nContent_Length: 0",
  }.each do |name, headers|
    define_method("test_underscore_framing_#{name}") do
      assert_invalid "#{GET_PREFIX}#{headers}\r\n\r\nHello World", UNDERSCORE_FRAMING_ERROR, status: 400
    end
  end

  def test_malformed_headers_no_return
    request = "GET / HTTP/1.1\r\nHost: test.com\r\nno-return: 10\nContent-Length: 11\r\n\r\nHello World"

    msg = "Invalid HTTP format, parsing fails. Bad headers\nHost: test.com\nno-return: 10\\nContent-Length: 11"

    assert_invalid request, msg
  end

  def test_malformed_headers_no_newline
    request = "GET / HTTP/1.1\r\nHost: test.com\r\nno-newline: 10\rContent-Length: 11\r\n\r\nHello World"

    msg = "Invalid HTTP format, parsing fails. Bad headers\nHost: test.com\nno-newline: 10\rContent-Length: 11"

    assert_invalid request, msg
  end

  def test_missing_host_http11
    assert_invalid "GET / HTTP/1.1\r\n\r\n",
      "Missing Host header",
      status: 400
  end
end

# Tests requests with invalid Content-Length header
class TestRequestContentLengthInvalid < TestRequestBase

  def test_multiple
    cl = [
      'Content-Length: 5',
      'Content-Length: 5'
    ].join "\r\n"

    assert_invalid "#{GET_PREFIX}#{cl}\r\n\r\nHello\r\n\r\n",
      'Invalid Content-Length: "5, 5"', status: 400
  end

  def test_bad_characters_1
    cl = 'Content-Length: 5.01'

    assert_invalid "#{GET_PREFIX}#{cl}\r\n\r\nHello\r\n\r\n",
     'Invalid Content-Length: "5.01"', status: 400
  end

  def test_bad_characters_2
    cl = 'Content-Length: +5'

    assert_invalid "#{GET_PREFIX}#{cl}\r\n\r\nHello\r\n\r\n",
      'Invalid Content-Length: "+5"', status: 400
  end

  def test_bad_characters_3
    cl = 'Content-Length: 5 test'

    assert_invalid "#{GET_PREFIX}#{cl}\r\n\r\nHello\r\n\r\n",
    'Invalid Content-Length: "5 test"', status: 400
  end
end

# Tests invalid chunked requests
class TestRequestChunkedInvalid < TestRequestBase

  def test_chunked_one_byte_run_content_length_limit_beats_malformed_following_chunk
    body = "#{"1\r\nA\r\n" * 5}BAD\r\n"
    request = "#{GET_PREFIX}Transfer-Encoding: chunked\r\n\r\n#{body}"

    assert_invalid(request, 'Payload Too Large', status: 413) { |client| client.http_content_length_limit = 3 }
  end

  def test_chunked_one_byte_run_terminator_checked_before_content_length_limit
    body = "1\r\nA\r\n1\r\nB\r\n1\r\nCXX"
    request = "#{GET_PREFIX}Transfer-Encoding: chunked\r\n\r\n#{body}"

    assert_invalid(request, 'Chunk size mismatch') { |client| client.http_content_length_limit = 2 }
  end

  def test_chunked_excess_cr_exceeded_after_fast_path_chunks
    ext = ";a=#{'x' * 3277}"
    # 5 bytes from 1-byte run (-5) + 5 * (3280 - 1) = 16390 >= MAX_CHUNK_EXCESS (16384)
    body = ("1\r\nX\r\n" * 5) + ("1#{ext}\r\nZ\r\n" * 5) + "0\r\n\r\n"
    request = "#{GET_PREFIX}Transfer-Encoding: chunked\r\n\r\n#{body}"

    assert_invalid(request, 'Maximum chunk excess detected')
  end

  def test_chunked_size_bad_characters_1
    te = 'Transfer-Encoding: chunked'
    chunked ='5.01'

    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n" \
      "1\r\nh\r\n#{chunked}\r\nHello\r\n0\r\n\r\n",
      "Invalid chunk size: '5.01'"
  end

  def test_chunked_size_bad_characters_2
    te = 'Transfer-Encoding: chunked'
    chunked ='+5'

    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n" \
      "1\r\nh\r\n#{chunked}\r\nHello\r\n0\r\n\r\n",
      "Invalid chunk size: '+5'"
  end

  def test_chunked_size_bad_characters_3
    te = 'Transfer-Encoding: chunked'
    chunked ='5 bad'

    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n" \
      "1\r\nh\r\n#{chunked}\r\nHello\r\n0\r\n\r\n",
      "Invalid chunk size: '5 bad'"
  end

  def test_chunked_size_bad_characters_4
    te = 'Transfer-Encoding: chunked'
    chunked ='0xA'

    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n" \
      "1\r\nh\r\n#{chunked}\r\nHelloHello\r\n0\r\n\r\n",
      "Invalid chunk size: '0xA'"
  end

  # size is less than bytesize, 4 < 'world'.bytesize
  def test_chunked_size_mismatch_1
    te = 'Transfer-Encoding: chunked'
    chunked =
      "5\r\nHello\r\n" \
      "4\r\nWorld\r\n" \
      "0\r\n\r\n"

    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n#{chunked}",
      "Chunk size mismatch"
  end

  # size is greater than bytesize, 6 > 'world'.bytesize
  def test_chunked_size_mismatch_2
    te = 'Transfer-Encoding: chunked'
    chunked =
      "5\r\nHello\r\n" \
      "6\r\nWorld\r\n" \
      "0\r\n\r\n"

    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n#{chunked}",
      "Chunk size mismatch"
  end

  def test_chunked_size_empty
    te = 'Transfer-Encoding: chunked'
    chunked = "\r\n\r\n"

    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n#{chunked}",
      "Chunk size cannot be empty or nil"
  end

  def test_padded_chunk_header_over_size_limit
    size = '1'.rjust(Puma::Client::MAX_CHUNK_HEADER_SIZE - 1, '0')
    assert_invalid "#{GET_PREFIX}Transfer-Encoding: chunked\r\n\r\n#{size}\r\nA\r\n0\r\n\r\n",
      "maximum size of chunk header exceeded"
  end

  # Reject sizes exceeding 15 significant hex digits, even with zero padding.
  def test_chunked_size_too_large
    te = 'Transfer-Encoding: chunked'
    ['1000000000000000', '10000000000000000', '01000000000000000'].each do |size|
      assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n#{size}\r\nA\r\n0\r\n\r\n",
        "Invalid chunk size: '#{size}'"
    end
  end

  # 15 significant hex digits is the maximum allowed chunk size.
  def test_chunked_size_max_hex_digits
    te = 'Transfer-Encoding: chunked'
    chunked = "fffffffffffffff\r\nHello"

    create_client "#{GET_PREFIX}#{te}\r\n\r\n#{chunked}"

    refute @client.ready
    assert @client.in_data_phase
  end

  def test_chunked_size_leading_space
    te = 'Transfer-Encoding: chunked'
    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n 5\r\nhello\r\n0\r\n\r\n",
      "Invalid chunk size: ' 5'"
  end

  def test_chunked_size_trailing_ows
    te = 'Transfer-Encoding: chunked'
    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n5 \r\nhello\r\n0\r\n\r\n",
      "Invalid chunk size: '5 '"
  end

  def test_chunked_ext_bare_semicolon
    te = 'Transfer-Encoding: chunked'
    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n5;\r\nhello\r\n0\r\n\r\n",
      "Invalid chunk extension"
  end

  def test_chunked_ext_invalid_token
    te = 'Transfer-Encoding: chunked'
    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n5;bad[=x\r\nhello\r\n0\r\n\r\n",
      "Invalid chunk extension"
  end

  def test_chunked_ext_nul
    te = 'Transfer-Encoding: chunked'
    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n5;\x00ext\r\nhello\r\n0\r\n\r\n",
      "Invalid chunk extension"
  end

  def test_chunked_ext_bare_cr
    te = 'Transfer-Encoding: chunked'
    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n5;a\rX\r\nhello\r\n0\r\n\r\n",
      "Invalid chunk extension"
  end

  def test_chunked_ext_bare_lf
    te = 'Transfer-Encoding: chunked'
    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n5;\nhello\r\n0\r\n\r\n",
      "Invalid chunk header: bare LF"
  end

  def test_chunked_trailer_bare_lf
    te = 'Transfer-Encoding: chunked'
    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n5\r\nhello\r\n0\r\n\n",
      "Invalid chunk trailer: bare LF"
  end
end

# Tests invalid Transfer-Ecoding headers
class TestRequestTransferEncodingInvalid < TestRequestBase

  def test_transfer_encoding_invalid_syntax_rejected_as_400
    ['"chunked"', "chunked garbage"].each do |val|
      req = "POST / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: #{val}\r\n\r\n0\r\n\r\n"
      assert_invalid req, "Invalid Transfer-Encoding, invalid syntax: '#{val}'"
      assert_equal 400, @client.error_status_code
    end
  end

  def test_chunked_not_last
    te = [
      'Transfer-Encoding: chunked',
      'Transfer-Encoding: gzip'
    ].join "\r\n"

    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n#{CHUNKED}",
      "Invalid Transfer-Encoding, last value must be chunked: 'chunked, gzip'"
  end

  def test_transfer_encoding_empty_list_elements_accepted
    [", chunked", ",chunked", "chunked, ", ", , chunked ,"].each do |val|
      req = "POST / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: #{val}\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
      create_client req
      assert_equal "hello", @client.body.read
    end

    req = "POST / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: , ,\r\n\r\n0\r\n\r\n"
    assert_invalid req, "Invalid Transfer-Encoding, empty value"
    assert_equal 400, @client.error_status_code
  end

  def test_chunked_multiple
    te = [
      'Transfer-Encoding: chunked',
      'Transfer-Encoding: gzip',
      'Transfer-Encoding: chunked'
    ].join "\r\n"

    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n#{CHUNKED}",
      "Invalid Transfer-Encoding, multiple chunked: 'chunked, gzip, chunked'"
  end

  def test_invalid_single
    te = 'Transfer-Encoding: xchunked'

    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n#{CHUNKED}",
      "Invalid Transfer-Encoding, unknown value: 'xchunked'",
      err: Puma::HttpParserError501
  end

  def test_invalid_multiple
    [%w[x_gzip gzip chunked], %w[gzip chunked], %w[deflate chunked], %w[compress chunked]].each do |codings|
      te = codings.map { |coding| "Transfer-Encoding: #{coding}" }.join "\r\n"
      assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n#{CHUNKED}",
        "Invalid Transfer-Encoding, unsupported value: '#{codings.join(', ')}'",
        err: Puma::HttpParserError501
    end
  end

  def test_single_not_chunked
    te = 'Transfer-Encoding: gzip'

    assert_invalid "#{GET_PREFIX}#{te}\r\n\r\n#{CHUNKED}",
      "Invalid Transfer-Encoding, single value must be chunked: 'gzip'"
  end

  def test_te_with_content_length
    headers = "Transfer-Encoding: chunked\r\nContent-Length: 5"

    assert_invalid "#{GET_PREFIX}#{headers}\r\n\r\nhello",
      "Invalid Transfer-Encoding, cannot be combined with Content-Length"
  end

  def test_te_empty_value
    assert_invalid "#{GET_PREFIX}Transfer-Encoding: \r\n\r\n",
      "Invalid Transfer-Encoding, empty value"
  end

  def test_te_in_http_10_rejected
    assert_invalid "POST / HTTP/1.0\r\nConnection: keep-alive\r\nTransfer-Encoding: chunked\r\n\r\n#{CHUNKED}",
      "Invalid Transfer-Encoding, not allowed in HTTP/1.0"
  end
end

class TestRequestLongRuns < TestRequestBase

  RUN = 40_000

  def create_client(request)
    io = StringIO.new request
    io.define_singleton_method(:to_io) { self }
    io.define_singleton_method :peeraddr, PEER_ADDR
    @client = Puma::Client.new io, {}
    @client.supported_http_methods = HTTP_METHODS
    @client.try_to_finish
  end

  def assert_quick
    start = Process.clock_gettime Process::CLOCK_MONOTONIC
    yield
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, 1
  end

  def test_blanks_inside_transfer_encoding_element
    te = "x#{' ' * RUN}x,chunked"
    assert_quick do
      assert_invalid "#{GET_PREFIX}Transfer-Encoding: #{te}\r\n\r\n",
        "Invalid Transfer-Encoding, invalid syntax: '#{te}'", status: 400
    end
  end

  def test_blanks_inside_expect_element
    assert_quick do
      create_client "#{GET_PREFIX}Expect: x#{' ' * RUN}x\r\n\r\n"
    end
    assert @client.ready
  end

  def test_long_token_before_bad_protocol
    assert_quick do
      assert_invalid "GET / HTTP/1.1#{'a' * RUN} b\r\nHost: test.com\r\n\r\n",
        "Invalid HTTP format, parsing fails. Bad protocol b"
    end
  end
end

# Tests RFC 9110/9112 compliance checks
class TestRequestCompliance < TestRequestBase

  def test_asterisk_with_get_rejected
    assert_invalid "GET * HTTP/1.1\r\nHost: test.com\r\n\r\n",
      "Invalid request-target '*' for GET"
  end

  def test_asterisk_with_options_allowed
    create_client "OPTIONS * HTTP/1.1\r\nHost: test.com\r\n\r\n"
    assert_equal '*', @client.env[REQUEST_URI]
    assert_equal 'OPTIONS', @client.env[REQUEST_METHOD]
  end

  def test_duplicate_host_same_rejected
    assert_invalid "GET / HTTP/1.1\r\nHost: test.com\r\nHost: test.com\r\n\r\n",
      "Invalid Host header"
  end

  def test_duplicate_host_different_rejected
    assert_invalid "GET / HTTP/1.1\r\nHost: test.com\r\nHost: other.com\r\n\r\n",
      "Invalid Host header"
  end

  def test_host_with_comma_rejected
    assert_invalid "GET / HTTP/1.1\r\nHost: test.com, other.com\r\n\r\n",
      "Invalid Host header"
  end

  def test_host_with_userinfo_rejected
    assert_invalid "GET / HTTP/1.1\r\nHost: user@test.com\r\n\r\n",
      "Invalid Host header"
  end

  def test_absolute_form_empty_host_rejected
    ["GET http://:80/x HTTP/1.1\r\nHost: example.com\r\n\r\n",
     "GET https:///x HTTP/1.1\r\nHost: example.com\r\n\r\n"].each do |req|
      assert_invalid req, "Invalid request-target: empty host"
      assert_equal 400, @client.error_status_code
    end
  end

  def test_host_with_path_rejected
    assert_invalid "GET / HTTP/1.1\r\nHost: test.com/path\r\n\r\n",
      "Invalid Host header"
  end

  def test_non_ascii_url_rejected
    req = "GET /caf\xC3\xA9 HTTP/1.1\r\nHost: test.com\r\n\r\n".b
    assert_raises(Puma::HttpParserError) { create_client req }
  end

  def test_overlong_utf8_url_rejected
    req = "GET /\xC0\xAF HTTP/1.1\r\nHost: test.com\r\n\r\n".b
    assert_raises(Puma::HttpParserError) { create_client req }
  end

  def test_version_leading_zeros_rejected
    assert_raises(Puma::HttpParserError) do
      create_client "GET / HTTP/01.01\r\nHost: test.com\r\n\r\n"
    end
  end

  def test_invalid_major_version_505
    assert_raises(Puma::HttpParserError) do
      create_client "GET / HTTP/9.9\r\nHost: test.com\r\n\r\n"
    end
    assert_equal 505, @client.error_status_code
  end

  def test_h2_preface_505
    assert_raises(Puma::HttpParserError) do
      create_client "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
    end
    assert_equal 505, @client.error_status_code
  end

  def test_cr_only_line_ending_rejected
    assert_raises(Puma::HttpParserError) do
      create_client "GET / HTTP/1.1\rHost: test.com\r\n\r\n"
    end
  end

  def test_no_100_continue_for_http10
    [
      "Expect: 100-continue",
      "Expect: 100-CONTINUE",
      "Expect: 100-continue\r\nExpect: 100-continue",
    ].each do |expect_header|
      written = +""
      req = "POST / HTTP/1.0\r\nHost: test.com\r\n#{expect_header}\r\nContent-Length: 5\r\n\r\nhello"
      create_client(req) do |client|
        client.io.define_singleton_method(:write_nonblock) { |str, **| written << str; str.bytesize }
      end

      assert_empty written, "HTTP/1.0 must ignore #{expect_header.inspect}"
      assert_equal "hello", @client.body.read
    end
  end

  def test_100_continue_rfc9110_variants
    [
      "Expect: 100-continue",
      "Expect: 100-Continue",
      "Expect: 100-CONTINUE",
      "Expect: 100-cOnTiNuE",
      "Expect: 100-continue\r\nExpect: 100-continue",
      "Expect: 100-continue, 100-CONTINUE",
      "Expect: , 100-continue",
      "Expect: 100-continue, ",
      "Expect: , \t 100-Continue \t ,",
      "Expect:  \t 100-continue \t ",
      "Expect: other, 100-continue",
    ].each do |expect_header|
      # Content-Length framing
      written = +""
      req = "POST / HTTP/1.1\r\nHost: test.com\r\n#{expect_header}\r\nContent-Length: 5\r\n\r\nhello"
      create_client(req) do |client|
        client.io.define_singleton_method(:write_nonblock) { |str, **| written << str; str.bytesize }
      end

      assert_equal "HTTP/1.1 100 Continue\r\n\r\n", written,
        "Expected 100 Continue for Content-Length with #{expect_header.inspect}"
      assert_equal "hello", @client.body.read

      # Chunked framing
      written = +""
      req = "POST / HTTP/1.1\r\nHost: test.com\r\n#{expect_header}\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
      create_client(req) do |client|
        client.io.define_singleton_method(:write_nonblock) { |str, **| written << str; str.bytesize }
      end

      assert_equal "HTTP/1.1 100 Continue\r\n\r\n", written,
        "Expected 100 Continue for chunked with #{expect_header.inspect}"
      assert_equal "hello", @client.body.read
    end
  end

  def test_no_100_continue_for_non_matching_expect
    [
      "Expect: other",
      "Expect: ",
      "Expect: , , \t ,",
      "Expect: 100-continue-extra",
      "Expect: x100-continue",
      "Expect: 100-continue;foo=bar",
    ].each do |expect_header|
      written = +""
      req = "POST / HTTP/1.1\r\nHost: test.com\r\n#{expect_header}\r\nContent-Length: 5\r\n\r\nhello"
      create_client(req) do |client|
        client.io.define_singleton_method(:write_nonblock) { |str, **| written << str; str.bytesize }
      end

      assert_empty written, "Did not expect 100 Continue for #{expect_header.inspect}"
      assert_equal "hello", @client.body.read
    end
  end

  def test_no_100_continue_before_te_cl_rejection
    written = +""
    req = "POST / HTTP/1.1\r\nHost: test.com\r\nExpect: 100-continue\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\nhello"
    assert_raises(Puma::HttpParserError) do
      create_client(req) do |client|
        client.io.define_singleton_method(:write_nonblock) { |str, **| written << str; str.bytesize }
      end
    end

    assert_empty written
  end

  def test_http12_requires_host
    assert_invalid "GET / HTTP/1.2\r\n\r\n", "Missing Host header"
  end

  def test_chunked_ext_utf8_non_ascii_does_not_raise_encoding_error
    req = "POST / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n\r\n5;ext=\"caf\u00e9\"\r\nhello\r\n0\r\n\r\n"
    create_client req
    assert_equal "hello", @client.body.read
  end

  def test_host_ipv6_validation
    %w[
      [::1]
      [::1]:8080
      [::]
      [2001:db8::1]
      [1:2:3:4:5:6:7:8]
      [::ffff:127.0.0.1]
      [1:2:3:4:5:6:127.0.0.1]:443
    ].each do |host|
      create_client "GET / HTTP/1.1\r\nHost: #{host}\r\n\r\n"
      assert_equal host, @client.env['HTTP_HOST']
    end

    %w[
      [1::2::3]
      [1:2:3:4:5:6:7:8:9]
      [1:2:3:4:5:6:7:8::]
      [:::1]
      [:1]
      [1:]
      [12345::1]
      [::ffff:256.0.0.1]
      [::ffff:01.0.0.1]
    ].each do |host|
      assert_invalid "GET / HTTP/1.1\r\nHost: #{host}\r\n\r\n", "Invalid Host header"
    end
  end

  def test_host_reg_name_sub_delims_allowed
    %w[
      example.com;80
      example.com;80:8080
      a!$&'()*+,;=b
      a%20b
    ].each do |host|
      create_client "GET / HTTP/1.1\r\nHost: #{host}\r\n\r\n"
      assert_equal host, @client.env['HTTP_HOST']
    end

    create_client "GET / HTTP/1.1\r\nHost: example.com;80\r\n\r\n"
    @client.normalize_env
    assert_equal 'example.com;80', @client.env['SERVER_NAME']
    assert_equal '80', @client.env['SERVER_PORT']
  end

  def test_host_empty_reg_name_with_port
    create_client "GET / HTTP/1.1\r\nHost: :\r\n\r\n"
    @client.normalize_env
    assert_equal ':', @client.env['HTTP_HOST']
    assert_equal '', @client.env['SERVER_NAME']
    refute @client.env.key?('SERVER_PORT')

    create_client "GET / HTTP/1.1\r\nHost: :80\r\n\r\n"
    @client.normalize_env
    assert_equal ':80', @client.env['HTTP_HOST']
    assert_equal '', @client.env['SERVER_NAME']
    assert_equal '80', @client.env['SERVER_PORT']

    %w[:abc :: :80:90].each do |host|
      assert_invalid "GET / HTTP/1.1\r\nHost: #{host}\r\n\r\n", "Invalid Host header"
    end
  end

  def test_chunked_invalid_trailer_rejected
    req = "POST / HTTP/1.1\r\nHost: test.com\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nnot a field\r\n\r\n"
    assert_invalid req, "Invalid chunk trailer"
  end
end

# Tests reset clears per-request error state
class TestRequestReset < TestRequestBase

  def test_reset_clears_error_status_code
    first_request = "GET / HTTP/1.1\r\nHost: test.com\r\nConnection: Keep-Alive\r\n\r\n"
    second_request = "GET /next HTTP/1.1\r\nHost: test.com\r\n\r\n"

    create_client("#{first_request}#{second_request}") { |client|
      client.http_content_length_limit = 10
    }

    assert_equal '/', @client.env[REQUEST_PATH]
    assert_nil @client.error_status_code

    @client.reset

    assert @client.process_back_to_back_requests
    assert_equal '/next', @client.env[REQUEST_PATH]
    assert_nil @client.error_status_code
  end
end

class TestRequestPeerip < TestRequestBase

  def test_peerip_unmaps_ipv4_mapped_ipv6
    peer_addr = -> () { ["AF_INET6", 80, "::ffff:127.0.0.1", "::ffff:127.0.0.1"] }
    create_client("GET / HTTP/1.1\r\nHost: test.com\r\n\r\n", peer_addr: peer_addr)

    assert_equal "127.0.0.1", @client.peerip
    assert_equal "127.0.0.1", @client.env["REMOTE_ADDR"]
  end

  def test_remote_addr_header_fallback_unmaps_ipv4_mapped_ipv6
    peer_addr = -> () { ["AF_INET6", 80, "::ffff:10.1.2.3", "::ffff:10.1.2.3"] }
    create_client("GET / HTTP/1.1\r\nHost: test.com\r\n\r\n", peer_addr: peer_addr) { |client|
      client.remote_addr_header = "HTTP_X_REMOTE_IP"
    }

    assert_equal "10.1.2.3", @client.peerip
    assert_equal "10.1.2.3", @client.env["REMOTE_ADDR"]
  end

  def test_remote_addr_header_empty_and_separator_only_fall_back_to_socket
    peer_addr = -> () { ["AF_INET", 80, "10.1.2.3", "10.1.2.3"] }

    ["", ",", " , "].each do |val|
      create_client("GET / HTTP/1.1\r\nHost: test.com\r\nX-Remote-IP: #{val}\r\n\r\n", peer_addr: peer_addr) { |client|
        client.remote_addr_header = "HTTP_X_REMOTE_IP"
      }

      assert_equal "10.1.2.3", @client.peerip, "expected socket peerip for #{val.inspect}"
      assert_equal "10.1.2.3", @client.env["REMOTE_ADDR"], "expected socket REMOTE_ADDR for #{val.inspect}"
    end
  end

  def test_remote_addr_header_leading_comma_skips_empty_fields
    peer_addr = -> () { ["AF_INET", 80, "10.1.2.3", "10.1.2.3"] }
    create_client("GET / HTTP/1.1\r\nHost: test.com\r\nX-Remote-IP: , 203.0.113.7\r\n\r\n", peer_addr: peer_addr) { |client|
      client.remote_addr_header = "HTTP_X_REMOTE_IP"
    }

    assert_equal "203.0.113.7", @client.peerip
    assert_equal "203.0.113.7", @client.env["REMOTE_ADDR"]
  end

  def test_peerip_preserves_plain_ipv4
    create_client("GET / HTTP/1.1\r\nHost: test.com\r\n\r\n")

    assert_equal "127.0.0.1", @client.peerip
  end

  def test_peerip_preserves_native_ipv6
    peer_addr = -> () { ["AF_INET6", 80, "::1", "::1"] }
    create_client("GET / HTTP/1.1\r\nHost: test.com\r\n\r\n", peer_addr: peer_addr)

    assert_equal "::1", @client.peerip
  end
end

# Tests that the interim and error responses written while a request is being
# read never block. When a request arrives in more than one read, it is parsed
# by the reactor, which serves many connections with one thread, so a client
# that is not reading its socket must never stop that thread.
class TestRequestWriting < PumaTest

  PEER_ADDR = -> () { ["AF_INET", 80, "127.0.0.1", "127.0.0.1"] }

  def setup
    @ios = []
  end

  def teardown
    @ios.each do |io|
      io.close unless io.closed?
    rescue IOError
    end
    super
  end

  def create_socket_pair
    pair =
      if Puma::IS_WINDOWS
        Socket.pair Socket::AF_INET, Socket::SOCK_STREAM, 0
      else
        UNIXSocket.pair
      end
    @ios.concat pair
    pair
  end

  def create_client(io)
    io.define_singleton_method :peeraddr, PEER_ADDR
    client = Puma::Client.new io, {}
    client.supported_http_methods = :any
    client
  end

  # Writes to +io+ until not even one more byte fits, so that any later write
  # on it can only complete once the peer reads something.
  def fill_send_buffer(io)
    chunk = "x" * 65_536
    loop do
      break if io.write_nonblock(chunk, exception: false) == :wait_writable
    end
    loop do
      break if io.write_nonblock("x", exception: false) == :wait_writable
    end
  end

  def drain(io)
    loop do
      break if io.read_nonblock(65_536, exception: false) == :wait_readable
    end
  rescue EOFError, IOError
  end

  # Runs the block in a thread and returns true if it finished within +seconds+.
  # If it did not, the peer is drained so the writer can no longer be blocked.
  def finished_within(seconds, peer)
    thread = Thread.new do
      begin
        yield
      rescue StandardError
      end
      :finished
    end

    finished = thread.join(seconds)
    unless finished
      drain peer
      thread.join(1)
    end
    !finished.nil?
  end

  def test_100_continue_write_does_not_wait_for_a_client_that_is_not_reading
    io, peer = create_socket_pair
    client = create_client io

    fill_send_buffer io
    peer.syswrite "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length: 10\r\nExpect: 100-continue\r\n\r\n"

    finished = finished_within(2, peer) { client.try_to_finish }

    assert finished, "writing the 100 Continue response blocked for more than 2 s " \
      "while the client was not reading, so nothing else on that thread could run"
  end

  def test_408_write_does_not_wait_for_a_client_that_is_not_reading
    io, peer = create_socket_pair
    client = create_client io

    peer.syswrite "POST / HTTP/1.1\r\nHost: test.com\r\nContent-Length: 10\r\n\r\nabc"
    refute client.try_to_finish, "expected the request body to be incomplete"
    assert client.in_data_phase

    fill_send_buffer io

    finished = finished_within(2, peer) { client.timeout! }

    assert finished, "writing the 408 response blocked for more than 2 s " \
      "while the client was not reading, so nothing else on that thread could run"
  end
end

class TestRequestClientRequire < PumaTest
  def test_require_puma_client_after_puma
    lib = File.expand_path "../lib", __dir__
    output = IO.popen([RbConfig.ruby, "-I#{lib}", "-e", 'require "puma"; require "puma/client"'], err: [:child, :out], &:read)

    assert $?.success?, output
  end
end
