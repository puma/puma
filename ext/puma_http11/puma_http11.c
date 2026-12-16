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
static VALUE global_empty_body;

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
};

/*
 * A list of common HTTP headers we expect to receive.
 * This allows us to avoid repeatedly creating identical string
 * objects to be used with rb_hash_aset().
 */
#define COMMON_HTTP_FIELDS(f, fr) \
  f(ACCEPT) \
  f(ACCEPT_CHARSET) \
  f(ACCEPT_ENCODING) \
  f(ACCEPT_LANGUAGE) \
  f(ALLOW) \
  f(AUTHORIZATION) \
  f(CACHE_CONTROL) \
  f(CONNECTION) \
  f(CONTENT_ENCODING) \
  fr(CONTENT_LENGTH) \
  fr(CONTENT_TYPE) \
  f(COOKIE) \
  f(DATE) \
  f(DNT) \
  f(EXPECT) \
  f(FROM) \
  f(HOST) \
  f(IF_MATCH) \
  f(IF_MODIFIED_SINCE) \
  f(IF_NONE_MATCH) \
  f(IF_RANGE) \
  f(IF_UNMODIFIED_SINCE) \
  f(KEEP_ALIVE) \
  f(MAX_FORWARDS) \
  f(ORIGIN) \
  f(PRAGMA) \
  f(PRIORITY) \
  f(PROXY_AUTHORIZATION) \
  f(RANGE) \
  f(REFERER) \
  f(SEC_CH_UA) \
  f(SEC_CH_UA_MOBILE) \
  f(SEC_CH_UA_PLATFORM) \
  f(SEC_FETCH_DEST) \
  f(SEC_FETCH_MODE) \
  f(SEC_FETCH_SITE) \
  f(SEC_FETCH_USER) \
  f(TE) \
  f(TRAILER) \
  f(TRANSFER_ENCODING) \
  f(UPGRADE) \
  f(UPGRADE_INSECURE_REQUESTS) \
  f(USER_AGENT) \
  f(VIA) \
  f(WARNING) \
  f(X_FORWARDED_FOR) \
  f(X_FORWARDED_HOST) \
  f(X_FORWARDED_PORT) \
  f(X_FORWARDED_PROTO) \
  f(X_REAL_IP) \
  f(X_REQUEST_ID) \
  f(X_REQUESTED_WITH)

enum common_field_id {
#define CF_ENUM(N) CF_##N,
  COMMON_HTTP_FIELDS(CF_ENUM, CF_ENUM)
#undef CF_ENUM
  CF_COUNT
};

static const struct common_field common_http_fields[CF_COUNT] = {
#define CF_F(N)  { (sizeof(#N) - 1), #N, 0 },
#define CF_FR(N) { (sizeof(#N) - 1), #N, 1 },
  COMMON_HTTP_FIELDS(CF_F, CF_FR)
#undef CF_F
#undef CF_FR
};

static VALUE common_field_values[CF_COUNT];

static void init_common_fields(void)
{
  unsigned i;
  const struct common_field *cf = common_http_fields;
  char tmp[256]; /* MAX_FIELD_NAME_LENGTH */
  memcpy(tmp, HTTP_PREFIX, HTTP_PREFIX_LEN);

  for (i = 0; i < CF_COUNT; cf++, i++) {
    common_field_values[i] = Qnil;
    rb_global_variable(&common_field_values[i]);
    if (cf->raw) {
      common_field_values[i] = rb_enc_interned_str(cf->name, cf->len, rb_utf8_encoding());
    } else {
      memcpy(tmp + HTTP_PREFIX_LEN, cf->name, cf->len + 1);
      common_field_values[i] = rb_enc_interned_str(tmp, HTTP_PREFIX_LEN + cf->len, rb_utf8_encoding());
    }
  }

  global_http_host = common_field_values[CF_HOST];
  global_http_cookie = common_field_values[CF_COOKIE];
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
    if (!(host_char_table[(unsigned char)s[i]] & 1) &&
        (!s[i] || !strchr("!$&'()*+,;=:", s[i]))) return 0;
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
      if (host_char_table[c] & 1) {
        i++;
      } else if (c == '%' && i + 2 < len &&
                 (host_char_table[(unsigned char)s[i + 1]] & 2) &&
                 (host_char_table[(unsigned char)s[i + 2]] & 2)) {
        i += 3;
      } else {
        rb_raise(eHttpParserError, "Invalid Host header");
      }
    }
    if (i == 0) {
      rb_raise(eHttpParserError, "Invalid Host header");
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
#define UP(i) snake_upcase_table[(unsigned char)field[(i)]]
#define MATCH(id) \
  (field_name_eql(common_http_fields[CF_##id].name, field, common_http_fields[CF_##id].len) \
    ? common_field_values[CF_##id] : Qnil)

  switch (flen) {
    case 2:
      return MATCH(TE);
    case 3:
      switch (UP(0)) {
        case 'D': return MATCH(DNT);
        case 'V': return MATCH(VIA);
        default:  return Qnil;
      }
    case 4:
      switch (UP(0)) {
        case 'D': return MATCH(DATE);
        case 'F': return MATCH(FROM);
        case 'H': return MATCH(HOST);
        default:  return Qnil;
      }
    case 5:
      switch (UP(0)) {
        case 'A': return MATCH(ALLOW);
        case 'R': return MATCH(RANGE);
        default:  return Qnil;
      }
    case 6:
      switch (UP(0)) {
        case 'A': return MATCH(ACCEPT);
        case 'C': return MATCH(COOKIE);
        case 'E': return MATCH(EXPECT);
        case 'O': return MATCH(ORIGIN);
        case 'P': return MATCH(PRAGMA);
        default:  return Qnil;
      }
    case 7:
      switch (UP(0)) {
        case 'R': return MATCH(REFERER);
        case 'T': return MATCH(TRAILER);
        case 'U': return MATCH(UPGRADE);
        case 'W': return MATCH(WARNING);
        default:  return Qnil;
      }
    case 8:
      switch (UP(0)) {
        case 'I':
          switch (UP(3)) {
            case 'M': return MATCH(IF_MATCH);
            case 'R': return MATCH(IF_RANGE);
            default:  return Qnil;
          }
        case 'P': return MATCH(PRIORITY);
        default:  return Qnil;
      }
    case 9:
      switch (UP(0)) {
        case 'S': return MATCH(SEC_CH_UA);
        case 'X': return MATCH(X_REAL_IP);
        default:  return Qnil;
      }
    case 10:
      switch (UP(0)) {
        case 'C': return MATCH(CONNECTION);
        case 'K': return MATCH(KEEP_ALIVE);
        case 'U': return MATCH(USER_AGENT);
        default:  return Qnil;
      }
    case 12:
      switch (UP(0)) {
        case 'C': return MATCH(CONTENT_TYPE);
        case 'M': return MATCH(MAX_FORWARDS);
        case 'X': return MATCH(X_REQUEST_ID);
        default:  return Qnil;
      }
    case 13:
      switch (UP(0)) {
        case 'A': return MATCH(AUTHORIZATION);
        case 'C': return MATCH(CACHE_CONTROL);
        case 'I': return MATCH(IF_NONE_MATCH);
        default:  return Qnil;
      }
    case 14:
      switch (UP(0)) {
        case 'A': return MATCH(ACCEPT_CHARSET);
        case 'C': return MATCH(CONTENT_LENGTH);
        case 'S':
          switch (UP(10)) {
            case 'D': return MATCH(SEC_FETCH_DEST);
            case 'M': return MATCH(SEC_FETCH_MODE);
            case 'S': return MATCH(SEC_FETCH_SITE);
            case 'U': return MATCH(SEC_FETCH_USER);
            default:  return Qnil;
          }
        default:  return Qnil;
      }
    case 15:
      switch (UP(0)) {
        case 'A':
          switch (UP(7)) {
            case 'E': return MATCH(ACCEPT_ENCODING);
            case 'L': return MATCH(ACCEPT_LANGUAGE);
            default:  return Qnil;
          }
        case 'X': return MATCH(X_FORWARDED_FOR);
        default:  return Qnil;
      }
    case 16:
      switch (UP(0)) {
        case 'C': return MATCH(CONTENT_ENCODING);
        case 'S': return MATCH(SEC_CH_UA_MOBILE);
        case 'X':
          switch (UP(12)) {
            case 'H': return MATCH(X_FORWARDED_HOST);
            case 'P': return MATCH(X_FORWARDED_PORT);
            case 'W': return MATCH(X_REQUESTED_WITH);
            default:  return Qnil;
          }
        default:  return Qnil;
      }
    case 17:
      switch (UP(0)) {
        case 'I': return MATCH(IF_MODIFIED_SINCE);
        case 'T': return MATCH(TRANSFER_ENCODING);
        case 'X': return MATCH(X_FORWARDED_PROTO);
        default:  return Qnil;
      }
    case 18:
      return MATCH(SEC_CH_UA_PLATFORM);
    case 19:
      switch (UP(0)) {
        case 'I': return MATCH(IF_UNMODIFIED_SINCE);
        case 'P': return MATCH(PROXY_AUTHORIZATION);
        default:  return Qnil;
      }
    case 25:
      return MATCH(UPGRADE_INSECURE_REQUESTS);
    default:
      return Qnil;
  }
#undef UP
#undef MATCH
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
    int has_underscore = 0;
    assert(new_size < BUFFER_LEN);

    memcpy(hp->buf, HTTP_PREFIX, HTTP_PREFIX_LEN);
    for (i = 0; i < flen; i++) {
      char c = snake_upcase_table[(unsigned char)field[i]];
      name[i] = c;
      if (c == ',') has_underscore = 1;
    }
    if (has_underscore) {
      hp->has_underscore = 1;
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
  hp->body = length == 0 ? global_empty_body : rb_str_new(at, length);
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
  hp->has_underscore = 0;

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
  http->has_underscore = 0;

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
  http->has_underscore = 0;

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
 *    parser.has_underscore? -> true/false
 *
 * Tells you whether any parsed header name contained an underscore.
 */
static VALUE HttpParser_has_underscore(VALUE self)
{
  puma_parser *http = HttpParser_unwrap(self);

  return http->has_underscore ? Qtrue : Qfalse;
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

  global_empty_body = Qnil;
  rb_global_variable(&global_empty_body);
  global_empty_body = rb_enc_interned_str("", 0, rb_ascii8bit_encoding());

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
  rb_define_method(cHttpParser, "has_underscore?", HttpParser_has_underscore, 0);
  rb_define_method(cHttpParser, "body", HttpParser_body, 0);
  init_snake_upcase_table();
  init_common_fields();

#ifdef HAVE_OPENSSL_BIO_H
  Init_mini_ssl(mPuma);
#endif
}
