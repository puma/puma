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

  def test_has_underscore
    skip_if :jruby

    parser = Puma::HttpParser.new
    refute_predicate parser, :has_underscore?

    req = {}
    parser.execute(
      req,
      "GET / HTTP/1.1\r\nHost: example.com\r\nSec-Fetch-Site: same-origin\r\nX-Custom-Header: 1\r\n\r\n",
      0
    )
    assert_predicate parser, :finished?
    refute_predicate parser, :has_underscore?

    %w[
      X_Custom
      Content_Length
      Content_Type
      Transfer_Encoding
      Sec_Fetch_Site
      X_Forwarded_Proto
    ].each do |header|
      parser.reset
      refute_predicate parser, :has_underscore?

      req = {}
      parser.execute(
        req,
        "GET / HTTP/1.1\r\n#{header}: 1\r\nHost: example.com\r\n\r\n",
        0
      )
      assert_predicate parser, :finished?
      assert_predicate parser, :has_underscore?, "expected has_underscore? for #{header}"
      assert_equal "1", req["HTTP_#{header.upcase.tr('_', ',')}"]
    end

    # Incremental execute across chunks preserves has_underscore?
    parser.reset
    req = {}
    part1 = "GET / HTTP/1.1\r\nX_Split: 1\r\n"
    nread = parser.execute(req, part1, 0)
    refute_predicate parser, :finished?
    assert_predicate parser, :has_underscore?

    full = "#{part1}Host: example.com\r\n\r\n"
    parser.execute(req, full, nread)
    assert_predicate parser, :finished?
    assert_predicate parser, :has_underscore?

    # Reset clears has_underscore? for subsequent clean requests
    parser.reset
    refute_predicate parser, :has_underscore?
    req = {}
    parser.execute(req, "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n", 0)
    assert_predicate parser, :finished?
    refute_predicate parser, :has_underscore?
  end

  COMMON_HEADERS = %w[
    ACCEPT ACCEPT_CHARSET ACCEPT_ENCODING ACCEPT_LANGUAGE ALLOW AUTHORIZATION
    CACHE_CONTROL CONNECTION CONTENT_ENCODING CONTENT_LENGTH CONTENT_TYPE COOKIE
    DATE DNT EXPECT FROM HOST IF_MATCH IF_MODIFIED_SINCE IF_NONE_MATCH IF_RANGE
    IF_UNMODIFIED_SINCE KEEP_ALIVE MAX_FORWARDS ORIGIN PRAGMA PRIORITY
    PROXY_AUTHORIZATION RANGE REFERER SEC_CH_UA SEC_CH_UA_MOBILE SEC_CH_UA_PLATFORM
    SEC_FETCH_DEST SEC_FETCH_MODE SEC_FETCH_SITE SEC_FETCH_USER TE TRAILER
    TRANSFER_ENCODING UPGRADE UPGRADE_INSECURE_REQUESTS USER_AGENT VIA WARNING
    X_FORWARDED_FOR X_FORWARDED_HOST X_FORWARDED_PORT X_FORWARDED_PROTO X_REAL_IP
    X_REQUEST_ID X_REQUESTED_WITH
  ].freeze
  RAW_COMMON_HEADERS = %w[CONTENT_LENGTH CONTENT_TYPE].freeze

  def test_common_and_modern_headers_normalized_and_joined
    parser = Puma::HttpParser.new

    COMMON_HEADERS.each do |canonical|
      expected_key = RAW_COMMON_HEADERS.include?(canonical) ? canonical : "HTTP_#{canonical}"
      wire_base = canonical.tr('_', '-')
      variants = [wire_base.downcase, wire_base.upcase, wire_base.split('-').map(&:capitalize).join('-')]

      variants.each do |wire|
        parser.reset
        req = {}
        value = canonical == "HOST" ? "example.com" : "val-1"
        parser.execute(req, "GET / HTTP/1.1\r\n#{wire}: #{value}\r\n\r\n", 0)
        assert_predicate parser, :finished?
        assert_equal value, req[expected_key], "failed for #{wire}"
      end

      next if canonical == "HOST"

      parser.reset
      req = {}
      parser.execute(req, "GET / HTTP/1.1\r\n#{wire_base}: first\r\n#{wire_base.downcase}: second\r\n\r\n", 0)
      expected_val = canonical == "COOKIE" ? "first; second" : "first, second"
      assert_equal expected_val, req[expected_key], "duplicate join failed for #{wire_base}"
    end

    # Same-length non-common headers should not collide with common headers
    non_common = %w[
      Ab Abc Abcd Abcde Abcdef Abcdefg
      If-Other Sec-Other X-Other-12 X-Custom-Id
      Sec-Fetch-Fake X-Forwarded-Fake X-Forwarded-Other
      Sec-Ch-Ua-Fake-Pad Upgrade-Insecure-Something
    ]
    non_common.each do |wire|
      parser.reset
      req = {}
      parser.execute(req, "GET / HTTP/1.1\r\n#{wire}: ok\r\n\r\n", 0)
      assert_equal "ok", req["HTTP_#{wire.upcase.tr('-', '_')}"]
    end
  end

  def test_parser_body_empty_and_non_empty
    parser = Puma::HttpParser.new
    assert_nil parser.body

    req = {}
    parser.execute(req, "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n", 0)
    assert_predicate parser, :finished?
    body1 = parser.body
    assert_equal "", body1
    assert_equal Encoding::ASCII_8BIT, body1.encoding

    parser.reset
    assert_nil parser.body unless Puma::IS_JRUBY

    req = {}
    parser.execute(req, "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n", 0)
    body2 = parser.body
    assert_equal "", body2
    unless Puma::IS_JRUBY
      assert_predicate body1, :frozen?
      assert_same body1, body2
    end

    parser.reset
    req = {}
    parser.execute(req, "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 5\r\n\r\nhello", 0)
    assert_predicate parser, :finished?
    assert_equal "hello", parser.body
    assert_equal Encoding::ASCII_8BIT, parser.body.encoding
    refute_predicate parser.body, :frozen?
  end
end
