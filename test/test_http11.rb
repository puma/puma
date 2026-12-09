# frozen_string_literal: true

# Copyright (c) 2011 Evan Phoenix
# Copyright (c) 2005 Zed A. Shaw

require_relative "helper"
require_relative "helpers/integration"
require "digest"

require "puma/puma_http11"

class Http11ParserTest < TestIntegration

  parallelize_me! unless ::Puma::IS_JRUBY && RUBY_DESCRIPTION.include?('x86_64-darwin')

  def test_parse_simple
    parser = Puma::HttpParser.new
    req = {}
    http = "GET /?a=1 HTTP/1.1\r\n\r\n"
    nread = parser.execute(req, http, 0)

    assert nread == http.length, "Failed to parse the full HTTP request"
    assert parser.finished?, "Parser didn't finish"
    assert !parser.error?, "Parser had error"
    assert nread == parser.nread, "Number read returned from execute does not match"

    assert_equal '/', req['REQUEST_PATH']
    assert_equal 'HTTP/1.1', req['SERVER_PROTOCOL']
    assert_equal '/?a=1', req['REQUEST_URI']
    assert_equal 'GET', req['REQUEST_METHOD']
    assert_nil req['FRAGMENT']
    assert_equal "a=1", req['QUERY_STRING']

    parser.reset
    assert parser.nread == 0, "Number read after reset should be 0"
  end

  def test_request_values_are_mutable_across_parser_reuse
    parser = Puma::HttpParser.new
    request = "GET / HTTP/1.1\r\nHost: example.com:456\r\n\r\n"
    expected = {
      'REQUEST_METHOD' => 'GET',
      'SERVER_PROTOCOL' => 'HTTP/1.1',
      'HTTP_HOST' => 'example.com:456',
    }

    2.times do
      env = {}
      parser.execute(env, request, 0)
      assert_equal expected, env.slice(*expected.keys)

      expected.each_key { |key| env[key].replace('changed') }
      parser.reset
    end
  end

  def test_parse_escaping_in_query
    parser = Puma::HttpParser.new
    req = {}
    http = "GET /admin/users?search=%27%%27 HTTP/1.1\r\n\r\n"
    nread = parser.execute(req, http, 0)

    assert nread == http.length, "Failed to parse the full HTTP request"
    assert parser.finished?, "Parser didn't finish"
    assert !parser.error?, "Parser had error"
    assert nread == parser.nread, "Number read returned from execute does not match"

    assert_equal '/admin/users?search=%27%%27', req['REQUEST_URI']
    assert_equal "search=%27%%27", req['QUERY_STRING']

    parser.reset
    assert parser.nread == 0, "Number read after reset should be 0"
  end

  def test_parse_absolute_uri
    parser = Puma::HttpParser.new
    req = {}
    http = "GET http://192.168.1.96:3000/api/v1/matches/test?1=1 HTTP/1.1\r\n\r\n"
    nread = parser.execute(req, http, 0)

    assert nread == http.length, "Failed to parse the full HTTP request"
    assert parser.finished?, "Parser didn't finish"
    assert !parser.error?, "Parser had error"
    assert nread == parser.nread, "Number read returned from execute does not match"

    assert_equal "GET", req['REQUEST_METHOD']
    assert_equal 'http://192.168.1.96:3000/api/v1/matches/test?1=1', req['REQUEST_URI']
    assert_equal 'HTTP/1.1', req['SERVER_PROTOCOL']

    assert_nil req['REQUEST_PATH']
    assert_nil req['FRAGMENT']
    assert_nil req['QUERY_STRING']

    parser.reset
    assert parser.nread == 0, "Number read after reset should be 0"

  end

  def test_parse_dumbfuck_headers
    parser = Puma::HttpParser.new
    req = {}
    should_be_good = "GET / HTTP/1.1\r\naaaaaaaaaaaaa:++++++++++\r\n\r\n"
    nread = parser.execute(req, should_be_good, 0)
    assert_equal should_be_good.length, nread
    assert parser.finished?
    assert !parser.error?
  end

  def test_parse_error
    parser = Puma::HttpParser.new
    req = {}
    bad_http = "GET / SsUTF/1.1"

    error = false
    begin
      parser.execute(req, bad_http, 0)
    rescue
      error = true
    end

    assert error, "failed to throw exception"
    assert !parser.finished?, "Parser shouldn't be finished"
    assert parser.error?, "Parser SHOULD have error"
  end

  def test_rejects_fragment_in_request_target
    parser = Puma::HttpParser.new

    [
      "GET /admin# HTTP/1.1\r\n\r\n",
      "GET /forums/1/topics/2375?page=1#posts-17408 HTTP/1.1\r\n\r\n",
      "GET http://h/p#x HTTP/1.1\r\n\r\n",
    ].each do |get|
      assert_raises(Puma::HttpParserError, "expected #{get.inspect} to be rejected") do
        parser.execute({}, get, 0)
      end
      parser.reset
    end
  end

  def test_accepts_percent_encoded_hash
    parser = Puma::HttpParser.new
    req = {}
    parser.execute(req, "GET /a%23b?c=%23d HTTP/1.1\r\n\r\n", 0)

    assert parser.finished?
    assert_equal '/a%23b', req['REQUEST_PATH']
    assert_equal 'c=%23d', req['QUERY_STRING']
    assert_nil req['FRAGMENT']
  end

  def test_semicolon_in_path
    parser = Puma::HttpParser.new
    req = {}
    get = "GET /forums/1/path;stillpath/2375?page=1 HTTP/1.1\r\n\r\n"

    parser.execute(req, get, 0)

    assert parser.finished?
    assert_equal '/forums/1/path;stillpath/2375?page=1', req['REQUEST_URI']
    assert_equal '/forums/1/path;stillpath/2375', req['REQUEST_PATH']
  end

  REJECTED_PATH_CHARS = ['{', '}', '`', '\\']

  def test_rejects_unescaped_characters_in_path
    parser = Puma::HttpParser.new

    REJECTED_PATH_CHARS.each do |char|
      get = "GET /path#{char}here HTTP/1.1\r\n\r\n"

      assert_raises(Puma::HttpParserError, "expected #{char.inspect} in path to be rejected") do
        parser.execute({}, get, 0)
      end
      parser.reset
    end
  end

  def test_accepts_browser_unescaped_characters_in_path
    parser = Puma::HttpParser.new
    req = {}
    parser.execute(req, "GET /a|b[c]^d HTTP/1.1\r\n\r\n", 0)

    assert parser.finished?
    assert_equal '/a|b[c]^d', req['REQUEST_PATH']
  end

  def test_accepts_browser_unescaped_characters_in_query
    parser = Puma::HttpParser.new
    req = {}
    parser.execute(req, "GET /search?filter[status]=active&q={a}|b^c`d\\e HTTP/1.1\r\n\r\n", 0)

    assert parser.finished?
    assert_equal 'filter[status]=active&q={a}|b^c`d\\e', req['QUERY_STRING']
  end

  def test_parse_absolute_uri_with_ipv6_literal
    parser = Puma::HttpParser.new
    req = {}
    http = "GET http://[::1]:9292/x HTTP/1.1\r\n\r\n"
    nread = parser.execute(req, http, 0)

    assert_equal http.length, nread
    assert parser.finished?
    refute parser.error?
    assert_equal 'http://[::1]:9292/x', req['REQUEST_URI']
  end

  # lame random garbage maker
  def rand_data(min, max, readable=true)
    count = min + ((rand(max)+1) *10).to_i
    res = count.to_s + "/"

    if readable
      res << Digest(:SHA1).hexdigest(rand(count * 100).to_s) * (count / 40)
    else
      data = Digest(:SHA1).digest(rand(count * 100).to_s) * (count / 20)
      # Guarantee there is an invalid byte at the end of the string
      data.setbyte(data.bytesize - 1, 0x1)
      res << data
    end

    res
  end

  def test_get_const_length
    skip_unless :jruby

    envs = %w[
      PUMA_REQUEST_URI_MAX_LENGTH
      PUMA_REQUEST_PATH_MAX_LENGTH
      PUMA_QUERY_STRING_MAX_LENGTH
    ]
    default_exp = [1024 * 12, 8192, 10 * 1024]
    tests = [{ envs: %w[60000 61000 62000], exp: [60000, 61000, 62000], error_indexes: [] },
             { envs: ['', 'abc', nil], exp: default_exp, error_indexes: [1] },
             { envs: %w[-4000 0 3000.45], exp: default_exp, error_indexes: [0, 1, 2] }]
    cli_config = <<~CONFIG
        app do |_|
          [200, {}, [JSONSerialization.generate({
                       MAX_REQUEST_URI_LENGTH:      org.jruby.puma.Http11::MAX_REQUEST_URI_LENGTH,
                       MAX_REQUEST_PATH_LENGTH:     org.jruby.puma.Http11::MAX_REQUEST_PATH_LENGTH,
                       MAX_QUERY_STRING_LENGTH:     org.jruby.puma.Http11::MAX_QUERY_STRING_LENGTH,
                       MAX_REQUEST_URI_LENGTH_ERR:  org.jruby.puma.Http11::MAX_REQUEST_URI_LENGTH_ERR,
                       MAX_REQUEST_PATH_LENGTH_ERR: org.jruby.puma.Http11::MAX_REQUEST_PATH_LENGTH_ERR,
                       MAX_QUERY_STRING_LENGTH_ERR: org.jruby.puma.Http11::MAX_QUERY_STRING_LENGTH_ERR })]]
        end
    CONFIG

    tests.each do |conf|
      cli_server 'test/rackup/hello.ru',
        env: {envs[0]  => conf[:envs][0], envs[1] => conf[:envs][1], envs[2] => conf[:envs][2]},
        merge_err: true,
        config: cli_config

      sleep 0.25
      result = JSON.parse read_body(connect)

      assert_equal conf[:exp][0], result['MAX_REQUEST_URI_LENGTH']
      assert_equal conf[:exp][1], result['MAX_REQUEST_PATH_LENGTH']
      assert_equal conf[:exp][2], result['MAX_QUERY_STRING_LENGTH']

      assert_includes result['MAX_REQUEST_URI_LENGTH_ERR'], "longer than the #{conf[:exp][0]} allowed length"
      assert_includes result['MAX_REQUEST_PATH_LENGTH_ERR'], "longer than the #{conf[:exp][1]} allowed length"
      assert_includes result['MAX_QUERY_STRING_LENGTH_ERR'], "longer than the #{conf[:exp][2]} allowed length"

      conf[:error_indexes].each do |index|
        assert_includes @server_log, "The value #{conf[:envs][index]} for #{envs[index]} is invalid. "\
          "Using default value #{default_exp[index]} instead"
      end

      stop_server
     end
  end

  def test_max_uri_path_length
    parser = Puma::HttpParser.new
    req = {}

    # Support URI path length to a max of 8192
    path = "/" + rand_data(7000, 100)
    http = "GET #{path} HTTP/1.1\r\n\r\n"
    parser.execute(req, http, 0)
    assert_equal path, req['REQUEST_PATH']
    parser.reset

    # Raise exception if URI path length > 8192
    path = "/" + rand_data(9000, 100)
    http = "GET #{path} HTTP/1.1\r\n\r\n"
    assert_raises Puma::HttpParserError do
      parser.execute(req, http, 0)
    end
    parser.reset
  end

  def test_horrible_queries
    parser = Puma::HttpParser.new

    # then that large header names are caught
    10.times do |c|
      get = "GET /#{rand_data(10,120)} HTTP/1.1\r\nX-#{rand_data(1024, 1024+(c*1024))}: Test\r\n\r\n"
      assert_raises Puma::HttpParserError do
        parser.execute({}, get, 0)
      end
      parser.reset
    end

    # then that large mangled field values are caught
    10.times do |c|
      get = "GET /#{rand_data(10,120)} HTTP/1.1\r\nX-Test: #{rand_data(1024, 1024+(c*1024), false)}\r\n\r\n"
      assert_raises Puma::HttpParserError do
        parser.execute({}, get, 0)
      end
      parser.reset
    end

    # then large headers are rejected too
    mult = TRUFFLE ? 10 : 80
    get = "GET /#{rand_data(10,120)} HTTP/1.1\r\n" \
      "#{"X-Test: test\r\n" * (mult * 1024)}"
    assert_raises Puma::HttpParserError do
      parser.execute({}, get, 0)
    end
    parser.reset

    # finally just that random garbage gets blocked all the time
    10.times do |c|
      get = "GET #{rand_data(1024, 1024+(c*1024), false)} #{rand_data(1024, 1024+(c*1024), false)}\r\n\r\n"
      assert_raises Puma::HttpParserError do
        parser.execute({}, get, 0)
      end
      parser.reset
    end
  end

  def test_trims_whitespace_from_headers
    parser = Puma::HttpParser.new
    req = {}
    http = "GET / HTTP/1.1\r\nX-Strip-Me: \t Strip This \t      \r\n\r\n"

    parser.execute(req, http, 0)

    assert_equal "Strip This", req["HTTP_X_STRIP_ME"]
  end

  def test_newline_smuggler
    parser = Puma::HttpParser.new
    req = {}
    http = "GET / HTTP/1.1\r\nHost: localhost:8080\r\nDummy: x\nDummy2: y\r\n\r\n"

    parser.execute(req, http, 0) rescue nil # We test the raise elsewhere.

    assert parser.error?, "Parser SHOULD have error"
  end

  def test_newline_smuggler_two
    parser = Puma::HttpParser.new
    req = {}
    http = "GET / HTTP/1.1\r\nHost: localhost:8080\r\nDummy: x\r\nDummy: y\nDummy2: z\r\n\r\n"

    parser.execute(req, http, 0) rescue nil

    assert parser.error?, "Parser SHOULD have error"
  end

  def test_htab_in_header_val
    parser = Puma::HttpParser.new
    req = {}
    http = "GET / HTTP/1.1\r\nHost: localhost:8080\r\nDummy: Valid\tValue\r\n\r\n"

    parser.execute(req, http, 0)

    assert_equal "Valid\tValue", req['HTTP_DUMMY']
  end

  def test_request_line_key_named_headers_are_http_prefixed
    keys = %w[QUERY_STRING REQUEST_PATH REQUEST_URI REQUEST_METHOD SERVER_PROTOCOL FRAGMENT]

    ['GET /p', 'GET /p?a=1', 'GET http://h/p', 'OPTIONS *'].each do |line|
      expected = {}
      Puma::HttpParser.new.execute(expected, "#{line} HTTP/1.1\r\nHost: h\r\n\r\n", 0)

      keys.each do |key|
        name = key.split('_').map(&:capitalize).join('-')
        req = {}
        Puma::HttpParser.new.execute(req, "#{line} HTTP/1.1\r\nHost: h\r\n#{name}: value\r\n\r\n", 0)

        assert_equal expected.slice(*keys), req.slice(*keys), "#{line} with #{name} header"
        assert_equal 'value', req["HTTP_#{key}"], "#{line} with #{name} header"
      end
    end
  end

  def test_execute_does_not_modify_frozen_input
    parser = Puma::HttpParser.new
    req = {}
    http = "GET / HTTP/1.1\r\ncontent-type: text/plain\r\nx-custom_header: 1\r\n\r\n".freeze
    original = http.bytes

    parser.execute(req, http, 0)

    assert parser.finished?
    assert_equal "text/plain", req['CONTENT_TYPE']
    assert_equal "1", req['HTTP_X_CUSTOM,HEADER']
    assert_equal original, http.bytes
  end

  def test_execute_does_not_modify_shared_input_buffer
    parser = Puma::HttpParser.new
    req = {}
    source = "GET / HTTP/1.1\r\nx-long-name: #{'v' * 4096}\r\n\r\n"
    original = source.bytes
    copy = source.dup # shares source's buffer until one of them is written to

    parser.execute(req, copy, 0)

    assert parser.finished?
    assert_equal 'v' * 4096, req['HTTP_X_LONG_NAME']
    assert_equal original, source.bytes
    assert_equal original, copy.bytes
  end

  def test_incremental_parse_at_all_split_points
    request = "POST /items/42?a=1&b=2 HTTP/1.1\r\n" \
              "Host: example.com:8080\r\n" \
              "Accept-Language: en-US\r\n" \
              "Accept-Language: fr-FR\r\n" \
              "X-Custom-One: value-one\r\n" \
              "X_Api_Key: secret1\r\n" \
              "X_Api_Key: secret2\r\n" \
              "Content-Length: 5\r\n\r\nhello"

    expected = {}
    base_parser = Puma::HttpParser.new
    base_nread = base_parser.execute(expected, request, 0)

    (1...(request.bytesize - 5)).each do |split_at|
      parser = Puma::HttpParser.new
      env = {}
      buf = request.byteslice(0, split_at).dup
      nread = parser.execute(env, buf, 0)
      refute parser.finished?, "should not finish at split #{split_at}"
      refute parser.error?, "should not error at split #{split_at}"

      buf << request.byteslice(split_at..)
      nread2 = parser.execute(env, buf, nread)

      assert parser.finished?, "should finish after second read at split #{split_at}"
      refute parser.error?, "should not error after second read at split #{split_at}"
      assert_equal base_nread, nread2, "nread mismatch at split #{split_at}"
      assert_equal expected, env, "env mismatch at split #{split_at}"
      assert_equal "hello", parser.body, "body mismatch at split #{split_at}"
    end
  end

  def test_incremental_parse_many_headers_and_byte_by_byte
    headers = Array.new(80) { |i| "X-Hdr-#{i}: val-#{i}\r\n" }.join
    request = "GET /many HTTP/1.1\r\nHost: example.com\r\n#{headers}\r\n"

    parser = Puma::HttpParser.new
    env = {}
    first = request.byteslice(0, 300).dup
    nread = parser.execute(env, first, 0)
    refute parser.finished?

    first << request.byteslice(300..)
    nread = parser.execute(env, first, nread)
    assert parser.finished?
    assert_equal request.bytesize, nread
    assert_equal "val-0", env["HTTP_X_HDR_0"]
    assert_equal "val-79", env["HTTP_X_HDR_79"]

    # Byte-by-byte incremental parse
    small = "GET /step?x=1 HTTP/1.1\r\nHost: example.com\r\nX-Foo: bar\r\n\r\nbody"
    parser.reset
    env2 = {}
    buf = +""
    nread = 0
    small.each_byte do |b|
      buf << b
      nread = parser.execute(env2, buf, nread)
      break if parser.finished?
    end
    assert parser.finished?
    assert_equal "bar", env2["HTTP_X_FOO"]
    assert_equal "/step", env2["REQUEST_PATH"]
    assert_equal "x=1", env2["QUERY_STRING"]
  end

  def test_incremental_parse_errors_on_continuation
    parser = Puma::HttpParser.new
    env = {}
    buf = +"GET / HTTP/1.1\r\nHost: example.com\r\nX-Ok: 1\r\n"
    nread = parser.execute(env, buf, 0)
    refute parser.finished?

    # Syntax error (bare LF) in continuation read
    buf << "Bad-Header: x\nNext: y\r\n\r\n"
    assert_raises(Puma::HttpParserError) do
      parser.execute(env, buf, nread)
    end
    assert parser.error?
    refute parser.finished?

    # Duplicate Host header in continuation read
    parser.reset
    env = {}
    buf = +"GET / HTTP/1.1\r\nHost: example.com\r\n"
    nread = parser.execute(env, buf, 0)
    buf << "Host: evil.com\r\n\r\n"
    assert_raises(Puma::HttpParserError) do
      parser.execute(env, buf, nread)
    end
  end

  def test_finalize_underscore_headers
    parser = Puma::HttpParser.new
    skip unless parser.respond_to?(:finalize_underscore_headers)

    # Allowed: normalizes non-colliding, preserves hyphenated collision, preserves unmaskable
    env = {}
    req = "GET / HTTP/1.1\r\nHost: example.com\r\n" \
          "X_Api_Key: k1\r\nX_Api_Key: k2\r\n" \
          "X-Forwarded-For: 1.1.1.1\r\nX_Forwarded_For: 2.2.2.2\r\n" \
          "Content_Length: 5\r\n\r\n"
    parser.execute(env, req, 0)
    GC.compact if GC.respond_to?(:compact)

    assert parser.finalize_underscore_headers(env, true)
    assert_equal "k1, k2", env["HTTP_X_API_KEY"]
    refute env.key?("HTTP_X,API,KEY")
    assert_equal "1.1.1.1", env["HTTP_X_FORWARDED_FOR"]
    refute env.key?("HTTP_X,FORWARDED,FOR")
    assert_equal "5", env["HTTP_CONTENT,LENGTH"]
    refute env.key?("HTTP_CONTENT_LENGTH")
    assert_equal ["X_API_KEY", "X_FORWARDED_FOR", "CONTENT_LENGTH"], env["puma.underscore_headers"]

    # Disallowed: drops all comma keys including unmaskable, still records puma.underscore_headers
    parser.reset
    env = {}
    parser.execute(env, req, 0)
    assert parser.finalize_underscore_headers(env, false)
    refute env.key?("HTTP_X_API_KEY")
    refute env.key?("HTTP_X,API,KEY")
    refute env.key?("HTTP_CONTENT,LENGTH")
    assert_equal "1.1.1.1", env["HTTP_X_FORWARDED_FOR"]
    assert_equal ["X_API_KEY", "X_FORWARDED_FOR", "CONTENT_LENGTH"], env["puma.underscore_headers"]

    # Overflow (>16 distinct underscored headers) signals fallback to Ruby scan
    parser.reset
    env = {}
    many = Array.new(20) { |i| "X_Under_#{i}: v#{i}\r\n" }.join
    parser.execute(env, "GET / HTTP/1.1\r\nHost: example.com\r\n#{many}\r\n", 0)
    refute parser.finalize_underscore_headers(env, true)
  end
end
