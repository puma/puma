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

  def test_absolute_uri_path_and_query_limits
    parser = Puma::HttpParser.new

    # Exact path limit (8192 bytes, including leading '/') is allowed
    valid_path_uri = "http://h/#{'a' * 8191}"
    req = {}
    parser.execute(req, "GET #{valid_path_uri} HTTP/1.1\r\n\r\n", 0)
    assert parser.finished?
    assert_equal valid_path_uri, req['REQUEST_URI']
    assert_nil req['REQUEST_PATH']
    parser.reset

    # Path length 8193 bytes is rejected, including with IPv6 and userinfo authorities
    [
      "http://h/#{'a' * 8192}",
      "http://[::1]:9292/#{'a' * 8192}",
      "http://user:pass@h:8080/#{'a' * 8192}",
    ].each do |uri|
      err = assert_raises(Puma::HttpParserError, "expected #{uri.bytesize}-byte URI to fail") do
        parser.execute({}, "GET #{uri} HTTP/1.1\r\n\r\n", 0)
      end
      assert_includes err.message, "HTTP element REQUEST_PATH"
      parser.reset
    end

    # Exact query limit (10240 bytes) is allowed with or without a path slash
    [
      "http://h/p?#{'a' * 10_240}",
      "http://h?#{'a' * 10_240}",
      "http://h?a=/#{'a' * 9000}",
      "http://h/#{'a' * 8191}?#{'b' * 4000}",
    ].each do |uri|
      req = {}
      parser.execute(req, "GET #{uri} HTTP/1.1\r\n\r\n", 0)
      assert parser.finished?, "expected #{uri.bytesize}-byte URI to parse"
      assert_equal uri, req['REQUEST_URI']
      parser.reset
    end

    # Query length 10241 bytes is rejected with or without a path slash
    [
      "http://h/p?#{'a' * 10_241}",
      "http://h?#{'a' * 10_241}",
    ].each do |uri|
      err = assert_raises(Puma::HttpParserError, "expected #{uri.bytesize}-byte URI to fail") do
        parser.execute({}, "GET #{uri} HTTP/1.1\r\n\r\n", 0)
      end
      assert_includes err.message, "HTTP element QUERY_STRING"
      parser.reset
    end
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

  def test_incremental_parse_on_pipelined_shared_body
    parser = Puma::HttpParser.new
    req1 = {}
    first = "GET /first HTTP/1.1\r\nHost: example.com\r\n\r\n"
    second_part1 = "GET /after?k=v HTTP/1.1\r\nHost: example.com\r\nAccept: 9R*0x\xFF".b
    second_part2 = "7t1uT2\r\n\r\n".b

    parser.execute(req1, first + second_part1, 0)
    assert parser.finished?
    assert_equal "/first", req1["REQUEST_PATH"]

    # On JRuby, parser.body shares the backing byte[] with a non-zero begin offset.
    buf = parser.body.dup
    parser.reset

    req2 = {}
    nread = parser.execute(req2, buf, 0)
    refute parser.finished?
    assert_equal second_part1.bytesize, nread

    buf << second_part2
    nread = parser.execute(req2, buf, nread)
    assert parser.finished?
    assert_equal (second_part1 + second_part2).bytesize, nread
    assert_equal "GET", req2["REQUEST_METHOD"]
    assert_equal "/after", req2["REQUEST_PATH"]
    assert_equal "k=v", req2["QUERY_STRING"]
    assert_equal "example.com", req2["HTTP_HOST"]
    assert_equal "9R*0x\xFF7t1uT2".b, req2["HTTP_ACCEPT"].b
  end
end
