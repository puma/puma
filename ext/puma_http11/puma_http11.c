/**
 * Copyright (c) 2005 Zed A. Shaw
 * You can redistribute it and/or modify it under the same terms as Ruby.
 * License 3-clause BSD
 */

#include "ruby.h"
#include "ruby/encoding.h"
#include <assert.h>
#include <string.h>
#include "http11_parser.h"

#ifdef HAVE_PRCTL
#include <sys/prctl.h>
#endif

#define ARRAY_SIZE(x) (sizeof(x)/sizeof(x[0]))

static VALUE eHttpParserError;

#define HTTP_PREFIX "HTTP_"
#define HTTP_PREFIX_LEN (sizeof(HTTP_PREFIX) - 1)

static VALUE global_request_method;
static VALUE global_request_uri;
static VALUE global_query_string;
static VALUE global_server_protocol;
static VALUE global_request_path;
static VALUE global_http_host;
static VALUE global_http_cookie;

/** Defines common length and error messages for input length validation. */
#define QUOTE(s) #s
#define EXPAND_MAX_LENGTH_VALUE(s) QUOTE(s)
#define DEF_MAX_LENGTH(N,length) const size_t MAX_##N##_LENGTH = length; const char *MAX_##N##_LENGTH_ERR = "HTTP element " # N  " is longer than the " EXPAND_MAX_LENGTH_VALUE(length) " allowed length (was %d)"

/** Validates the max length of given input and throws an HttpParserError exception if over. */
#define VALIDATE_MAX_LENGTH(len, N) if(len > MAX_##N##_LENGTH) { rb_raise(eHttpParserError, MAX_##N##_LENGTH_ERR, len); }

/** Defines global strings in the init method. */
static inline void DEF_GLOBAL(VALUE *var, const char *cstr)
{
  rb_global_variable(var);
  *var = rb_enc_interned_str_cstr(cstr, rb_utf8_encoding());
}

/* Defines the maximum allowed lengths for various input elements.*/
#ifndef PUMA_REQUEST_URI_MAX_LENGTH
#define PUMA_REQUEST_URI_MAX_LENGTH (1024 * 12)
#endif

#ifndef PUMA_REQUEST_PATH_MAX_LENGTH
#define PUMA_REQUEST_PATH_MAX_LENGTH (8192)
#endif

#ifndef PUMA_QUERY_STRING_MAX_LENGTH
#define PUMA_QUERY_STRING_MAX_LENGTH (1024 * 10)
#endif

DEF_MAX_LENGTH(FIELD_NAME, 256);
DEF_MAX_LENGTH(FIELD_VALUE, 80 * 1024);
DEF_MAX_LENGTH(REQUEST_URI, PUMA_REQUEST_URI_MAX_LENGTH);
DEF_MAX_LENGTH(REQUEST_PATH, PUMA_REQUEST_PATH_MAX_LENGTH);
DEF_MAX_LENGTH(QUERY_STRING, PUMA_QUERY_STRING_MAX_LENGTH);
DEF_MAX_LENGTH(HEADER, (1024 * (80 + 32)));

struct common_field {
  const size_t len;
  const char *name;
  int raw;
  VALUE value;
};

/*
 * A list of common HTTP headers we expect to receive.
 * This allows us to avoid repeatedly creating identical string
 * objects to be used with rb_hash_aset().
 */
static struct common_field common_http_fields[] = {
# define f(N) { (sizeof(N) - 1), N, 0, Qnil }
# define fr(N) { (sizeof(N) - 1), N, 1, Qnil }
  f("ACCEPT"),
  f("ACCEPT_CHARSET"),
  f("ACCEPT_ENCODING"),
  f("ACCEPT_LANGUAGE"),
  f("ALLOW"),
  f("AUTHORIZATION"),
  f("CACHE_CONTROL"),
  f("CONNECTION"),
  f("CONTENT_ENCODING"),
  fr("CONTENT_LENGTH"),
  fr("CONTENT_TYPE"),
  f("COOKIE"),
  f("DATE"),
  f("EXPECT"),
  f("FROM"),
  f("HOST"),
  f("IF_MATCH"),
  f("IF_MODIFIED_SINCE"),
  f("IF_NONE_MATCH"),
  f("IF_RANGE"),
  f("IF_UNMODIFIED_SINCE"),
  f("KEEP_ALIVE"), /* Firefox sends this */
  f("MAX_FORWARDS"),
  f("PRAGMA"),
  f("PROXY_AUTHORIZATION"),
  f("RANGE"),
  f("REFERER"),
  f("TE"),
  f("TRAILER"),
  f("TRANSFER_ENCODING"),
  f("UPGRADE"),
  f("USER_AGENT"),
  f("VIA"),
  f("X_FORWARDED_FOR"), /* common for proxies */
  f("X_REAL_IP"), /* common for proxies */
  f("WARNING")
# undef f
};

static void init_common_fields(void)
{
  unsigned i;
  struct common_field *cf = common_http_fields;
  char tmp[256]; /* MAX_FIELD_NAME_LENGTH */
  memcpy(tmp, HTTP_PREFIX, HTTP_PREFIX_LEN);

  for(i = 0; i < ARRAY_SIZE(common_http_fields); cf++, i++) {
    rb_global_variable(&cf->value);
    if(cf->raw) {
      cf->value = rb_enc_interned_str(cf->name, cf->len, rb_utf8_encoding());
    } else {
      memcpy(tmp + HTTP_PREFIX_LEN, cf->name, cf->len + 1);
      cf->value = rb_enc_interned_str(tmp, HTTP_PREFIX_LEN + cf->len, rb_utf8_encoding());
      if (cf->len == 4 && !memcmp(cf->name, "HOST", 4)) {
        global_http_host = cf->value;
      } else if (cf->len == 6 && !memcmp(cf->name, "COOKIE", 6)) {
        global_http_cookie = cf->value;
      }
    }
  }
}

static char snake_upcase_table[256];
static unsigned char host_char_table[256];

static void init_snake_upcase_table(void)
{
  unsigned i;
  for (i = 0; i < 256; i++) {
    if (i >= 'a' && i <= 'z')
      snake_upcase_table[i] = (char)(i & ~0x20);
    else if (i == '_')
      snake_upcase_table[i] = ',';
    else if (i == '-')
      snake_upcase_table[i] = '_';
    else
      snake_upcase_table[i] = (char)i;

    unsigned char flags = 0;
    if ((i >= 'a' && i <= 'z') || (i >= 'A' && i <= 'Z') ||
        (i >= '0' && i <= '9') || i == '.' || i == '_' || i == '~' || i == '-') {
      flags |= 1;
    }
    if ((i >= '0' && i <= '9') || (i >= 'a' && i <= 'f') || (i >= 'A' && i <= 'F')) {
      flags |= 2;
    }
    if (i >= '0' && i <= '9') {
      flags |= 4;
    }
    if (i == '!' || i == '$' || i == '&' || i == '\'' || i == '(' || i == ')' ||
        i == '*' || i == '+' || i == ',' || i == ';' || i == '=') {
      flags |= 8;
    }
    host_char_table[i] = flags;
  }
}

static void validate_ascii(const char *at, size_t length)
{
  const unsigned char *p = (const unsigned char *)at;
  unsigned char acc = 0;
  size_t i;
  for (i = 0; i < length; i++) {
    acc |= p[i];
  }
  if (acc & 0x80) {
    rb_raise(eHttpParserError, "Invalid HTTP format, non-ASCII byte in request URI");
  }
}

static const char *find_byte(const char *p, const char *end, char target)
{
  while (p < end) {
    if (*p == target) {
      return p;
    }
    p++;
  }
  return NULL;
}

/*
 * Origin-form targets trigger the request_path and query_string parser
 * callbacks, which enforce MAX_REQUEST_PATH_LENGTH and MAX_QUERY_STRING_LENGTH.
 * Absolute-form targets only trigger request_uri, so check their path and
 * query components against the same limits here.
 */
#if defined(__GNUC__) || defined(__clang__)
__attribute__((noinline))
#elif defined(_MSC_VER)
__declspec(noinline)
#endif
static void validate_absolute_uri_lengths(const char *at, size_t length)
{
  const char *end;
  const char *qmark;
  const char *target_end;
  const char *colon;

  if (at[0] == '*') {
    return;
  }

  end = at + length;
  qmark = find_byte(at, end, '?');
  target_end = qmark ? qmark : end;
  colon = find_byte(at, target_end, ':');

  if (colon != NULL) {
    if (colon + 2 < target_end && colon[1] == '/' && colon[2] == '/') {
      const char *path_start = find_byte(colon + 3, target_end, '/');
      if (path_start != NULL) {
        size_t path_len = (size_t)(target_end - path_start);
        VALIDATE_MAX_LENGTH(path_len, REQUEST_PATH);
      }
    } else if (colon + 1 < target_end && colon[1] == '/') {
      size_t path_len = (size_t)(target_end - (colon + 1));
      VALIDATE_MAX_LENGTH(path_len, REQUEST_PATH);
    }
  }

  if (qmark != NULL) {
    size_t query_len = (size_t)(end - (qmark + 1));
    VALIDATE_MAX_LENGTH(query_len, QUERY_STRING);
  }
}

static int validate_ipv4(const char *s, size_t len)
{
  size_t i = 0;
  int octets = 0;

  while (i < len && octets < 4) {
    if (octets > 0) {
      if (s[i] != '.') return 0;
      i++;
      if (i >= len) return 0;
    }
    size_t start = i;
    int val = 0;
    while (i < len && (host_char_table[(unsigned char)s[i]] & 4)) {
      if (i - start >= 3) return 0;
      val = val * 10 + (s[i] - '0');
      i++;
    }
    size_t digits = i - start;
    if (digits == 0 || val > 255) return 0;
    if (digits > 1 && s[start] == '0') return 0;
    octets++;
  }
  return octets == 4 && i == len;
}

static int validate_ipv6(const char *s, size_t len)
{
  size_t i = 0;
  int groups = 0;
  int seen_elision = 0;

  if (len == 0) return 0;

  if (s[0] == ':') {
    if (len < 2 || s[1] != ':') return 0;
    seen_elision = 1;
    i = 2;
    if (i == len) return 1;
  }

  while (i < len) {
    /* Check if this segment contains a '.', which must be a trailing IPv4 address */
    size_t j = i;
    int has_dot = 0;
    while (j < len && s[j] != ':') {
      if (s[j] == '.') {
        has_dot = 1;
        break;
      }
      j++;
    }
    if (has_dot) {
      if (!validate_ipv4(s + i, len - i)) return 0;
      groups += 2;
      break;
    }

    size_t start = i;
    while (i < len && (host_char_table[(unsigned char)s[i]] & 2)) {
      i++;
    }
    size_t digits = i - start;
    if (digits == 0 || digits > 4) return 0;
    groups++;

    if (i == len) break;
    if (s[i] != ':') return 0;
    i++;
    if (i == len) return 0;
    if (s[i] == ':') {
      if (seen_elision) return 0;
      seen_elision = 1;
      i++;
      if (i == len) break;
      if (s[i] == ':') return 0;
    }
  }

  return seen_elision ? (groups <= 7) : (groups == 8);
}

static int validate_ip_literal(const char *s, size_t len)
{
  if (len == 0 || (s[0] != 'v' && s[0] != 'V')) return validate_ipv6(s, len);
  size_t i = 1;
  while (i < len && (host_char_table[(unsigned char)s[i]] & 2)) i++;
  if (i == 1 || i >= len || s[i++] != '.' || i == len) return 0;
  for (; i < len; i++) {
    if (!(host_char_table[(unsigned char)s[i]] & (1 | 8)) && s[i] != ':') return 0;
  }
  return 1;
}

static void validate_host(const char *s, size_t len)
{
  size_t i = 0;
  if (s[0] == '[') {
    i = 1;
    while (i < len && s[i] != ']') {
      i++;
    }
    if (i == 1 || i >= len || s[i] != ']' || !validate_ip_literal(s + 1, i - 1)) {
      rb_raise(eHttpParserError, "Invalid Host header");
    }
    i++;
  } else {
    while (i < len && s[i] != ':') {
      unsigned char c = (unsigned char)s[i];
      if (host_char_table[c] & (1 | 8)) {
        i++;
      } else if (c == '%' && i + 2 < len &&
                 (host_char_table[(unsigned char)s[i + 1]] & 2) &&
                 (host_char_table[(unsigned char)s[i + 2]] & 2)) {
        i += 3;
      } else {
        rb_raise(eHttpParserError, "Invalid Host header");
      }
    }
  }
  if (i < len) {
    if (s[i] != ':') {
      rb_raise(eHttpParserError, "Invalid Host header");
    }
    i++;
    while (i < len) {
      if (!(host_char_table[(unsigned char)s[i]] & 4)) {
        rb_raise(eHttpParserError, "Invalid Host header");
      }
      i++;
    }
  }
}

static inline int field_name_eql(const char *expected, const char *raw, size_t len)
{
  size_t i;
  for (i = 0; i < len; i++) {
    if (expected[i] != snake_upcase_table[(unsigned char)raw[i]])
      return 0;
  }
  return 1;
}

static VALUE find_common_field_value(const char *field, size_t flen)
{
  unsigned i;
  struct common_field *cf = common_http_fields;
  for(i = 0; i < ARRAY_SIZE(common_http_fields); i++, cf++) {
    if (cf->len == flen && field_name_eql(cf->name, field, flen))
      return cf->value;
  }
  return Qnil;
}

static int is_ows(const char c) {
    return c == ' ' || c == '\t';
}

static void http_field(puma_parser* hp, const char *field, size_t flen,
                                 const char *value, size_t vlen)
{
  VALUE f = Qnil;
  VALUE v;

  VALIDATE_MAX_LENGTH(flen, FIELD_NAME);
  VALIDATE_MAX_LENGTH(vlen, FIELD_VALUE);

  f = find_common_field_value(field, flen);

  if (f == Qnil) {
    /*
     * We got a strange header that we don't have a memoized value for.
     * Normalize the field name into the parser's scratch buffer, after the
     * HTTP_ prefix, leaving the caller's String untouched.
     */
    size_t i;
    size_t new_size = HTTP_PREFIX_LEN + flen;
    char *name = hp->buf + HTTP_PREFIX_LEN;
    assert(new_size < BUFFER_LEN);

    memcpy(hp->buf, HTTP_PREFIX, HTTP_PREFIX_LEN);
    for (i = 0; i < flen; i++) {
      name[i] = snake_upcase_table[(unsigned char)field[i]];
    }

    f = rb_enc_interned_str(hp->buf, new_size, rb_utf8_encoding());
  }

  while (vlen > 0 && is_ows(value[vlen - 1])) vlen--;
  while (vlen > 0 && is_ows(value[0])) {
      vlen--;
      value++;
  }

  /* check for duplicate header */
  v = rb_hash_aref(hp->request, f);

  if (f == global_http_host) {
    if (v != Qnil) {
      rb_raise(eHttpParserError, "Invalid Host header");
    }
    if (vlen > 0) {
      validate_host(value, vlen);
    }
  }

  if (v == Qnil) {
      v = rb_str_new(value, vlen);
      rb_hash_aset(hp->request, f, v);
  } else {
      rb_str_cat(v, f == global_http_cookie ? "; " : ", ", 2);
      rb_str_cat(v, value, vlen);
  }
}

static void request_method(puma_parser* hp, const char *at, size_t length)
{
  VALUE val = Qnil;

  val = rb_str_new(at, length);
  rb_hash_aset(hp->request, global_request_method, val);
}

static void request_uri(puma_parser* hp, const char *at, size_t length)
{
  VALUE val = Qnil;

  VALIDATE_MAX_LENGTH(length, REQUEST_URI);
  validate_ascii(at, length);
  if (length > 0 && at[0] != '/') {
    validate_absolute_uri_lengths(at, length);
  }

  val = rb_str_new(at, length);
  rb_hash_aset(hp->request, global_request_uri, val);
}

static void request_path(puma_parser* hp, const char *at, size_t length)
{
  VALUE val = Qnil;

  VALIDATE_MAX_LENGTH(length, REQUEST_PATH);

  val = rb_str_new(at, length);
  rb_hash_aset(hp->request, global_request_path, val);
}

static void query_string(puma_parser* hp, const char *at, size_t length)
{
  VALUE val = Qnil;

  VALIDATE_MAX_LENGTH(length, QUERY_STRING);

  val = rb_str_new(at, length);
  rb_hash_aset(hp->request, global_query_string, val);
}

static void server_protocol(puma_parser* hp, const char *at, size_t length)
{
  VALUE val = rb_str_new(at, length);
  rb_hash_aset(hp->request, global_server_protocol, val);
}

/** Finalizes the request header to have a bunch of stuff that's
  needed. */

static void header_done(puma_parser* hp, const char *at, size_t length)
{
  hp->body = rb_str_new(at, length);
}


static void HttpParser_mark(void *ptr) {
  puma_parser *hp = ptr;
  rb_gc_mark_movable(hp->request);
  rb_gc_mark_movable(hp->body);
}

static size_t HttpParser_size(const void *ptr) {
  return sizeof(puma_parser);
}

static void HttpParser_compact(void *ptr) {
  puma_parser *hp = ptr;
  hp->request = rb_gc_location(hp->request);
  hp->body = rb_gc_location(hp->body);
}

static const rb_data_type_t HttpParser_data_type = {
    .wrap_struct_name = "Puma::HttpParser",
    .function = {
      .dmark = HttpParser_mark,
      .dfree = RUBY_TYPED_DEFAULT_FREE,
      .dsize = HttpParser_size,
      .dcompact = HttpParser_compact,
    },
    .flags = RUBY_TYPED_FREE_IMMEDIATELY,
};

static VALUE HttpParser_alloc(VALUE klass)
{
  puma_parser *hp = ALLOC_N(puma_parser, 1);
  hp->http_field = http_field;
  hp->request_method = request_method;
  hp->request_uri = request_uri;
  hp->request_path = request_path;
  hp->query_string = query_string;
  hp->server_protocol = server_protocol;
  hp->header_done = header_done;
  hp->request = Qnil;

  puma_parser_init(hp);

  return TypedData_Wrap_Struct(klass, &HttpParser_data_type, hp);
}

static inline puma_parser *HttpParser_unwrap(VALUE self)
{
  puma_parser *http;
  TypedData_Get_Struct(self, puma_parser, &HttpParser_data_type, http);
  if (http == NULL) {
    rb_raise(rb_eArgError, "%s", "NULL http_parser found");
  }
  return http;
}

/**
 * call-seq:
 *    parser.new -> parser
 *
 * Creates a new parser.
 */
static VALUE HttpParser_init(VALUE self)
{
  puma_parser *http = HttpParser_unwrap(self);
  puma_parser_init(http);

  return self;
}


/**
 * call-seq:
 *    parser.reset -> nil
 *
 * Resets the parser to it's initial state so that you can reuse it
 * rather than making new ones.
 */
static VALUE HttpParser_reset(VALUE self)
{
  puma_parser *http = HttpParser_unwrap(self);
  puma_parser_init(http);

  return Qnil;
}


/**
 * call-seq:
 *    parser.finish -> true/false
 *
 * Finishes a parser early which could put in a "good" or bad state.
 * You should call reset after finish it or bad things will happen.
 */
static VALUE HttpParser_finish(VALUE self)
{
  puma_parser *http = HttpParser_unwrap(self);
  puma_parser_finish(http);

  return puma_parser_is_finished(http) ? Qtrue : Qfalse;
}


/**
 * call-seq:
 *    parser.execute(req_hash, data, start) -> Integer
 *
 * Takes a Hash and a String of data, parses the String of data filling in the Hash
 * returning an Integer to indicate how much of the data has been read.  No matter
 * what the return value, you should call HttpParser#finished? and HttpParser#error?
 * to figure out if it's done parsing or there was an error.
 *
 * This function now throws an exception when there is a parsing error.  This makes
 * the logic for working with the parser much easier.  You can still test for an
 * error, but now you need to wrap the parser with an exception handling block.
 *
 * The third argument allows for parsing a partial request and then continuing
 * the parsing from that position.  It needs all of the original data as well
 * so you have to append to the data buffer as you read.
 */
static VALUE HttpParser_execute(VALUE self, VALUE req_hash, VALUE data, VALUE start)
{
  puma_parser *http = HttpParser_unwrap(self);
  int from = 0;
  char *dptr = NULL;
  long dlen = 0;

  from = FIX2INT(start);
  dptr = RSTRING_PTR(data);
  dlen = (long)RSTRING_LEN(data);

  if(from >= dlen) {
    rb_raise(eHttpParserError, "%s", "Requested start is after data buffer end.");
  } else {
    http->request = req_hash;
    puma_parser_execute(http, dptr, dlen, from);

    VALIDATE_MAX_LENGTH(puma_parser_nread(http), HEADER);

    if(puma_parser_has_error(http)) {
      rb_raise(eHttpParserError, "%s", "Invalid HTTP format, parsing fails. Are you trying to open an SSL connection to a non-SSL Puma?");
    } else {
      return SIZET2NUM(puma_parser_nread(http));
    }
  }
}



/**
 * call-seq:
 *    parser.error? -> true/false
 *
 * Tells you whether the parser is in an error state.
 */
static VALUE HttpParser_has_error(VALUE self)
{
  puma_parser *http = HttpParser_unwrap(self);

  return puma_parser_has_error(http) ? Qtrue : Qfalse;
}


/**
 * call-seq:
 *    parser.finished? -> true/false
 *
 * Tells you whether the parser is finished or not and in a good state.
 */
static VALUE HttpParser_is_finished(VALUE self)
{
  puma_parser *http = HttpParser_unwrap(self);

  return puma_parser_is_finished(http) ? Qtrue : Qfalse;
}


/**
 * call-seq:
 *    parser.nread -> Integer
 *
 * Returns the amount of data processed so far during this processing cycle.  It is
 * set to 0 on initialize or reset calls and is incremented each time execute is called.
 */
static VALUE HttpParser_nread(VALUE self)
{
  puma_parser *http = HttpParser_unwrap(self);

  return SIZET2NUM(http->nread);
}

/**
 * call-seq:
 *    parser.body -> nil or String
 *
 * If the request included a body, returns it.
 */
static VALUE HttpParser_body(VALUE self) {
  puma_parser *http = HttpParser_unwrap(self);

  return http->body;
}

/**
 * call-seq:
 *    Puma.enable_child_subreaper -> true or false
 *
 * Marks the calling process as a child subreaper so that orphaned descendants
 * are reparented to it. Returns false where this is unsupported.
 */
static VALUE Puma_enable_child_subreaper(VALUE self) {
#ifdef HAVE_PRCTL
  if (prctl(PR_SET_CHILD_SUBREAPER, 1) < 0) {
    rb_sys_fail("prctl(PR_SET_CHILD_SUBREAPER)");
  }
  return Qtrue;
#else
  return Qfalse;
#endif
}

#ifdef HAVE_OPENSSL_BIO_H
void Init_mini_ssl(VALUE mod);
#endif

RUBY_FUNC_EXPORTED void Init_puma_http11(void)
{
#ifdef HAVE_RB_EXT_RACTOR_SAFE
  rb_ext_ractor_safe(true);
#endif

  VALUE mPuma = rb_define_module("Puma");
  VALUE cHttpParser = rb_define_class_under(mPuma, "HttpParser", rb_cObject);

  DEF_GLOBAL(&global_request_method, "REQUEST_METHOD");
  DEF_GLOBAL(&global_request_uri, "REQUEST_URI");
  DEF_GLOBAL(&global_query_string, "QUERY_STRING");
  DEF_GLOBAL(&global_server_protocol, "SERVER_PROTOCOL");
  DEF_GLOBAL(&global_request_path, "REQUEST_PATH");

  rb_global_variable(&eHttpParserError);
  eHttpParserError = rb_define_class_under(mPuma, "HttpParserError", rb_eStandardError);

  rb_define_singleton_method(mPuma, "enable_child_subreaper", Puma_enable_child_subreaper, 0);

  rb_define_alloc_func(cHttpParser, HttpParser_alloc);
  rb_define_method(cHttpParser, "initialize", HttpParser_init, 0);
  rb_define_method(cHttpParser, "reset", HttpParser_reset, 0);
  rb_define_method(cHttpParser, "finish", HttpParser_finish, 0);
  rb_define_method(cHttpParser, "execute", HttpParser_execute, 3);
  rb_define_method(cHttpParser, "error?", HttpParser_has_error, 0);
  rb_define_method(cHttpParser, "finished?", HttpParser_is_finished, 0);
  rb_define_method(cHttpParser, "nread", HttpParser_nread, 0);
  rb_define_method(cHttpParser, "body", HttpParser_body, 0);
  init_snake_upcase_table();
  init_common_fields();

#ifdef HAVE_OPENSSL_BIO_H
  Init_mini_ssl(mPuma);
#endif
}
