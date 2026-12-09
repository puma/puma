/**
 * Copyright (c) 2005 Zed A. Shaw
 * You can redistribute it and/or modify it under the same terms as Ruby.
 * License 3-clause BSD
 */

#include "ruby.h"
#include "ruby/encoding.h"
#include "ruby/io.h"
#include <assert.h>
#include <errno.h>
#include <stdint.h>
#include <string.h>
#include "http11_parser.h"

#ifdef HAVE_PRCTL
#include <sys/prctl.h>
#endif

#ifdef HAVE_SYS_SOCKET_H
#include <sys/socket.h>
#endif
#ifdef HAVE_NETINET_IN_H
#include <netinet/in.h>
#endif
#ifdef HAVE_NETINET_TCP_H
#include <netinet/tcp.h>
#endif
#ifdef HAVE_ARPA_INET_H
#include <arpa/inet.h>
#endif

#define ARRAY_SIZE(x) (sizeof(x)/sizeof(x[0]))

/* Parser metadata flags exposed as Puma::HttpParser::FLAG_* */
#define PUMA_FLAG_HAS_UNDERSCORE        (1U << 0)
#define PUMA_FLAG_HAS_CONTENT_LENGTH    (1U << 1)
#define PUMA_FLAG_HAS_TRANSFER_ENCODING (1U << 2)
#define PUMA_FLAG_HAS_EXPECT            (1U << 3)
#define PUMA_FLAG_HAS_CONNECTION        (1U << 4)
#define PUMA_FLAG_CONN_CLOSE            (1U << 5)
#define PUMA_FLAG_CONN_KEEP_ALIVE       (1U << 6)
#define PUMA_FLAG_HAS_HOST              (1U << 7)
#define PUMA_FLAG_HAS_PROXY_HTTPS       (1U << 8)
#define PUMA_FLAG_IS_HTTP_11            (1U << 9)
#define PUMA_FLAG_IS_HTTP_10            (1U << 10)
#define PUMA_FLAG_IS_HEAD               (1U << 11)

#define PUMA_READ_BUF_INIT_CAP 16384
#define PUMA_FAST_MAX_HEADERS  64

typedef struct {
  puma_parser parser; /* MUST be first member for safe cast from puma_parser* */
  uint32_t flags;
  VALUE host_name;
  VALUE host_port;
  VALUE cached_host_name;
  VALUE cached_host_port;
  VALUE cached_host_val;
  VALUE last_read_buf;
  VALUE last_path_val;
  const char *last_path_ptr;
  size_t last_path_len;
  char *host_cache;
  size_t host_cache_len;
  size_t host_cache_cap;
  char *read_buf;
  size_t read_buf_cap;
} puma_http_parser;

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

/* Interned common methods, protocols, and empty strings */
static VALUE global_method_get;
static VALUE global_method_post;
static VALUE global_method_put;
static VALUE global_method_delete;
static VALUE global_method_head;
static VALUE global_method_options;
static VALUE global_method_patch;
static VALUE global_method_trace;
static VALUE global_method_query;

static VALUE global_proto_http11;
static VALUE global_proto_http10;

static VALUE global_empty_bin_str;
static VALUE global_empty_utf8_str;
static VALUE global_ip_loopback_v4;
static VALUE global_ip_loopback_v6;

/* Symbols for read_and_parse return values */
static VALUE sym_fallback;
#if defined(HAVE_SYS_SOCKET_H) && defined(MSG_DONTWAIT)
static VALUE sym_wait_readable;
static VALUE sym_eof;
static VALUE sym_conn_reset;
static VALUE sym_parse_error;

static ID id_TCPSocket;
static ID id_UNIXSocket;
static VALUE cTCPSocket = Qundef;
static VALUE cUNIXSocket = Qundef;
#endif

/** Defines common length and error messages for input length validation. */
#define QUOTE(s) #s
#define EXPAND_MAX_LENGTH_VALUE(s) QUOTE(s)
#define DEF_MAX_LENGTH(N,length) const size_t MAX_##N##_LENGTH = length; const char *MAX_##N##_LENGTH_ERR = "HTTP element " # N  " is longer than the " EXPAND_MAX_LENGTH_VALUE(length) " allowed length (was %d)"

/** Validates the max length of given input and throws an HttpParserError exception if over. */
#define VALIDATE_MAX_LENGTH(len, N) if((len) > MAX_##N##_LENGTH) { rb_raise(eHttpParserError, MAX_##N##_LENGTH_ERR, (int)(len)); }

/** Defines global frozen UTF-8 strings in the init method. */
static inline void DEF_GLOBAL(VALUE *var, const char *cstr)
{
  *var = rb_enc_interned_str_cstr(cstr, rb_utf8_encoding());
  rb_gc_register_mark_object(*var);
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
  uint32_t flag_bit;
  VALUE value;
};

/*
 * Common HTTP headers pre-interned to avoid repeated string allocations and
 * hash-table lookups. Indexed by an O(1) open-addressed table built at init.
 */
static struct common_field common_http_fields[] = {
# define f(N)      { (sizeof(N) - 1), N, 0, 0, Qnil }
# define ff(N, F)  { (sizeof(N) - 1), N, 0, F, Qnil }
# define fr(N, F)  { (sizeof(N) - 1), N, 1, F, Qnil }
  f("ACCEPT"),
  f("ACCEPT_CHARSET"),
  f("ACCEPT_ENCODING"),
  f("ACCEPT_LANGUAGE"),
  f("ALLOW"),
  f("AUTHORIZATION"),
  f("CACHE_CONTROL"),
  f("CF_CONNECTING_IP"),
  ff("CONNECTION", PUMA_FLAG_HAS_CONNECTION),
  f("CONTENT_ENCODING"),
  fr("CONTENT_LENGTH", PUMA_FLAG_HAS_CONTENT_LENGTH),
  fr("CONTENT_TYPE", 0),
  f("COOKIE"),
  f("DATE"),
  f("DNT"),
  ff("EXPECT", PUMA_FLAG_HAS_EXPECT),
  f("FORWARDED"),
  f("FROM"),
  ff("HOST", PUMA_FLAG_HAS_HOST),
  f("IF_MATCH"),
  f("IF_MODIFIED_SINCE"),
  f("IF_NONE_MATCH"),
  f("IF_RANGE"),
  f("IF_UNMODIFIED_SINCE"),
  f("KEEP_ALIVE"),
  f("MAX_FORWARDS"),
  f("ORIGIN"),
  f("PRAGMA"),
  f("PRIORITY"),
  f("PROXY_AUTHORIZATION"),
  f("RANGE"),
  f("REFERER"),
  f("SEC_CH_UA"),
  f("SEC_CH_UA_MOBILE"),
  f("SEC_CH_UA_PLATFORM"),
  f("SEC_FETCH_DEST"),
  f("SEC_FETCH_MODE"),
  f("SEC_FETCH_SITE"),
  f("SEC_FETCH_USER"),
  f("TE"),
  f("TRAILER"),
  ff("TRANSFER_ENCODING", PUMA_FLAG_HAS_TRANSFER_ENCODING),
  f("TRUE_CLIENT_IP"),
  f("UPGRADE"),
  f("UPGRADE_INSECURE_REQUESTS"),
  f("USER_AGENT"),
  f("VIA"),
  f("WARNING"),
  f("X_AMZN_TRACE_ID"),
  f("X_CORRELATION_ID"),
  f("X_FORWARDED_FOR"),
  f("X_FORWARDED_HOST"),
  f("X_FORWARDED_PORT"),
  ff("X_FORWARDED_PROTO", PUMA_FLAG_HAS_PROXY_HTTPS),
  ff("X_FORWARDED_SCHEME", PUMA_FLAG_HAS_PROXY_HTTPS),
  ff("X_FORWARDED_SSL", PUMA_FLAG_HAS_PROXY_HTTPS),
  f("X_REAL_IP"),
  f("X_REQUESTED_WITH"),
  f("X_REQUEST_ID")
# undef f
# undef ff
# undef fr
};

#define COMMON_HASH_SIZE 256
#define COMMON_HASH_MASK (COMMON_HASH_SIZE - 1)
static int16_t common_field_hash_table[COMMON_HASH_SIZE];

static char snake_upcase_table[256];
static unsigned char host_char_table[256];
static unsigned char token_char_table[256];
static unsigned char path_char_table[256];
static unsigned char query_char_table[256];
static unsigned char method_char_table[256];

static inline uint32_t hash_normalized_key(unsigned char c0, unsigned char cm, unsigned char cl, size_t len)
{
  uint32_t h = (uint32_t)len * 33U;
  h = (h ^ c0) * 16777619U;
  h = (h ^ cm) * 16777619U;
  h = (h ^ cl) * 16777619U;
  return (h ^ (h >> 8)) & COMMON_HASH_MASK;
}

static void init_tables(void)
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

    unsigned char hflags = 0;
    if ((i >= 'a' && i <= 'z') || (i >= 'A' && i <= 'Z') ||
        (i >= '0' && i <= '9') || i == '.' || i == '_' || i == '~' || i == '-') {
      hflags |= 1;
    }
    if ((i >= '0' && i <= '9') || (i >= 'a' && i <= 'f') || (i >= 'A' && i <= 'F')) {
      hflags |= 2;
    }
    if (i >= '0' && i <= '9') {
      hflags |= 4;
    }
    host_char_table[i] = hflags;

    /* RFC token: ascii -- (CTL | tspecials), excluding ':' as well */
    unsigned char is_tok = 0;
    if (i > 32 && i < 127) {
      switch (i) {
        case '(': case ')': case '<': case '>': case '@':
        case ',': case ';': case ':': case '\\': case '"':
        case '/': case '[': case ']': case '?': case '=':
        case '{': case '}':
          is_tok = 0;
          break;
        default:
          is_tok = 1;
          break;
      }
    }
    token_char_table[i] = is_tok;

    /* Method = (upper | digit | "$" | "-" | "_" | ".") */
    method_char_table[i] =
      ((i >= 'A' && i <= 'Z') || (i >= '0' && i <= '9') ||
       i == '$' || i == '-' || i == '_' || i == '.') ? 1 : 0;

    /* ASCII query char: 0x21..0x7E except '"', '#', '<', '>' */
    unsigned char is_q = (i >= 0x21 && i <= 0x7E &&
                          i != '"' && i != '#' && i != '<' && i != '>') ? 1 : 0;
    query_char_table[i] = is_q;

    /* ASCII path char: query_char except '?', '{', '}', '`', '\\' */
    unsigned char is_p = (is_q && i != '?' &&
                          i != '{' && i != '}' && i != '`' && i != '\\') ? 1 : 0;
    path_char_table[i] = is_p;
  }
}

static void init_common_fields(void)
{
  unsigned i;
  struct common_field *cf = common_http_fields;
  char tmp[264];
  memcpy(tmp, HTTP_PREFIX, HTTP_PREFIX_LEN);

  for (i = 0; i < COMMON_HASH_SIZE; i++) {
    common_field_hash_table[i] = -1;
  }

  for (i = 0; i < ARRAY_SIZE(common_http_fields); cf++, i++) {
    if (cf->raw) {
      cf->value = rb_enc_interned_str(cf->name, cf->len, rb_utf8_encoding());
    } else {
      memcpy(tmp + HTTP_PREFIX_LEN, cf->name, cf->len + 1);
      cf->value = rb_enc_interned_str(tmp, HTTP_PREFIX_LEN + cf->len, rb_utf8_encoding());
      if (cf->len == 4 && memcmp(cf->name, "HOST", 4) == 0) {
        global_http_host = cf->value;
      } else if (cf->len == 6 && memcmp(cf->name, "COOKIE", 6) == 0) {
        global_http_cookie = cf->value;
      }
    }
    rb_gc_register_mark_object(cf->value);

    uint32_t slot = hash_normalized_key(
      (unsigned char)cf->name[0],
      (unsigned char)cf->name[cf->len >> 1],
      (unsigned char)cf->name[cf->len - 1],
      cf->len
    );
    while (common_field_hash_table[slot] != -1) {
      slot = (slot + 1) & COMMON_HASH_MASK;
    }
    common_field_hash_table[slot] = (int16_t)i;
  }
}

static void validate_ascii(const char *at, size_t length)
{
  const unsigned char *p = (const unsigned char *)at;
  unsigned char acc = 0;
  size_t i = 0;
  while (i + 8 <= length) {
    uint64_t w;
    memcpy(&w, p + i, 8);
    if (w & 0x8080808080808080ULL) {
      rb_raise(eHttpParserError, "Invalid HTTP format, non-ASCII byte in request URI");
    }
    i += 8;
  }
  for (; i < length; i++) {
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

/*
 * Validates Host header value and extracts host_name / host_port spans.
 * Returns 1 if valid, 0 if invalid.
 */
static int validate_and_split_host(const char *s, size_t len,
                                   size_t *name_len_out, int *has_colon_out,
                                   size_t *port_off_out, size_t *port_len_out)
{
  size_t i = 0;
  *has_colon_out = 0;
  *port_off_out = 0;
  *port_len_out = 0;

  if (len == 0) {
    *name_len_out = 0;
    return 1;
  }

  if (s[0] == '[') {
    i = 1;
    while (i < len && s[i] != ']') {
      i++;
    }
    if (i == 1 || i >= len || s[i] != ']' || !validate_ip_literal(s + 1, i - 1)) {
      return 0;
    }
    i++;
    *name_len_out = i;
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
        return 0;
      }
    }
    if (i == 0) {
      return 0;
    }
    *name_len_out = i;
  }

  if (i < len) {
    if (s[i] != ':') {
      return 0;
    }
    *has_colon_out = 1;
    i++;
    *port_off_out = i;
    while (i < len) {
      if (!(host_char_table[(unsigned char)s[i]] & 4)) {
        return 0;
      }
      i++;
    }
    *port_len_out = len - *port_off_out;
  }

  return 1;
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

static inline const struct common_field *find_common_field(const char *field, size_t flen)
{
  if (flen == 0) return NULL;
  uint32_t slot = hash_normalized_key(
    (unsigned char)snake_upcase_table[(unsigned char)field[0]],
    (unsigned char)snake_upcase_table[(unsigned char)field[flen >> 1]],
    (unsigned char)snake_upcase_table[(unsigned char)field[flen - 1]],
    flen
  );
  for (;;) {
    int16_t idx = common_field_hash_table[slot];
    if (idx < 0) return NULL;
    const struct common_field *cf = &common_http_fields[idx];
    if (cf->len == flen && field_name_eql(cf->name, field, flen)) {
      return cf;
    }
    slot = (slot + 1) & COMMON_HASH_MASK;
  }
}

static inline int is_ows(const char c)
{
  return c == ' ' || c == '\t';
}

static inline int ascii_is_ws(unsigned char c)
{
  return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\v' || c == '\f';
}

static inline int ascii_case_eql(const char *a, const char *b_lower, size_t len)
{
  size_t i;
  for (i = 0; i < len; i++) {
    unsigned char c = (unsigned char)a[i];
    if (c >= 'A' && c <= 'Z') c |= 0x20;
    if (c != (unsigned char)b_lower[i]) return 0;
  }
  return 1;
}

static void inspect_connection_value(puma_http_parser *wrapper, const char *val, size_t vlen, int is_duplicate)
{
  if (!is_duplicate) {
    if (vlen == 10 && ascii_case_eql(val, "keep-alive", 10)) {
      wrapper->flags |= PUMA_FLAG_CONN_KEEP_ALIVE;
      return;
    }
    if (vlen == 5 && ascii_case_eql(val, "close", 5)) {
      wrapper->flags |= PUMA_FLAG_CONN_CLOSE;
      return;
    }
  } else {
    /* Duplicate Connection header is joined with ", ", so it can no longer equal "keep-alive" */
    wrapper->flags &= ~PUMA_FLAG_CONN_KEEP_ALIVE;
  }

  /* Scan comma-separated tokens for "close" (matches Response#request_has_close?) */
  size_t i = 0;
  while (i < vlen) {
    while (i < vlen && (val[i] == ',' || ascii_is_ws((unsigned char)val[i]))) i++;
    size_t start = i;
    while (i < vlen && val[i] != ',') i++;
    size_t end = i;
    while (end > start && ascii_is_ws((unsigned char)val[end - 1])) end--;
    if (end - start == 5 && ascii_case_eql(val + start, "close", 5)) {
      wrapper->flags |= PUMA_FLAG_CONN_CLOSE;
      return;
    }
  }
}

static VALUE update_host_cache(puma_http_parser *wrapper, const char *value, size_t vlen)
{
  if (vlen == 0) {
    wrapper->host_name = global_empty_utf8_str;
    wrapper->host_port = Qnil;
    return global_empty_bin_str;
  }

  if (wrapper->host_cache && vlen == wrapper->host_cache_len &&
      !NIL_P(wrapper->cached_host_name) &&
      !NIL_P(wrapper->cached_host_val) &&
      memcmp(value, wrapper->host_cache, vlen) == 0) {
    wrapper->host_name = wrapper->cached_host_name;
    wrapper->host_port = wrapper->cached_host_port;
    return wrapper->cached_host_val;
  }

  size_t name_len = 0, port_off = 0, port_len = 0;
  int has_colon = 0;
  if (!validate_and_split_host(value, vlen, &name_len, &has_colon, &port_off, &port_len)) {
    rb_raise(eHttpParserError, "Invalid Host header");
  }

  VALUE hname = rb_obj_freeze(rb_utf8_str_new(value, (long)name_len));
  VALUE hport = Qnil;
  if (has_colon) {
    hport = port_len == 0 ? global_empty_utf8_str : rb_obj_freeze(rb_utf8_str_new(value + port_off, (long)port_len));
  }

  wrapper->host_name = hname;
  wrapper->host_port = hport;

  /* Cache on parser for subsequent keep-alive & recycled requests (cap at 512 bytes) */
  if (vlen <= 512) {
    if (wrapper->host_cache_cap < vlen) {
      size_t new_cap = vlen < 64 ? 64 : vlen;
      wrapper->host_cache = (char *)xrealloc(wrapper->host_cache, new_cap);
      wrapper->host_cache_cap = new_cap;
    }
    VALUE hval = rb_obj_freeze(rb_str_new(value, (long)vlen));
    memcpy(wrapper->host_cache, value, vlen);
    wrapper->host_cache_len = vlen;
    wrapper->cached_host_name = wrapper->host_name;
    wrapper->cached_host_port = wrapper->host_port;
    wrapper->cached_host_val = hval;
    return hval;
  }

  return rb_str_new(value, (long)vlen);
}

static void http_field(puma_parser *hp, const char *field, size_t flen,
                       const char *value, size_t vlen)
{
  puma_http_parser *wrapper = (puma_http_parser *)hp;
  VALUE f = Qnil;
  VALUE v;
  uint32_t flag_bit = 0;

  VALIDATE_MAX_LENGTH(flen, FIELD_NAME);
  VALIDATE_MAX_LENGTH(vlen, FIELD_VALUE);

  const struct common_field *cf = find_common_field(field, flen);
  if (cf != NULL) {
    f = cf->value;
    flag_bit = cf->flag_bit;
    wrapper->flags |= flag_bit;
  } else {
    char stack_buf[HTTP_PREFIX_LEN + 256 + 1];
    size_t i;
    size_t new_size = HTTP_PREFIX_LEN + flen;
    char *name = stack_buf + HTTP_PREFIX_LEN;

    memcpy(stack_buf, HTTP_PREFIX, HTTP_PREFIX_LEN);
    for (i = 0; i < flen; i++) {
      char c = snake_upcase_table[(unsigned char)field[i]];
      if (c == ',') {
        wrapper->flags |= PUMA_FLAG_HAS_UNDERSCORE;
      }
      name[i] = c;
    }

    f = rb_enc_interned_str(stack_buf, (long)new_size, rb_utf8_encoding());
  }

  while (vlen > 0 && is_ows(value[vlen - 1])) vlen--;
  while (vlen > 0 && is_ows(value[0])) {
    vlen--;
    value++;
  }

  /* Single lookup with Qundef avoids default_proc overhead */
  v = rb_hash_lookup2(hp->request, f, Qundef);

  if (f == global_http_host) {
    if (v != Qundef) {
      rb_raise(eHttpParserError, "Invalid Host header");
    }
    VALUE hval = update_host_cache(wrapper, value, vlen);
    rb_hash_aset(hp->request, f, hval);
    return;
  } else if (flag_bit == PUMA_FLAG_HAS_CONNECTION) {
    inspect_connection_value(wrapper, value, vlen, v != Qundef);
  }

  if (v == Qundef) {
    v = rb_str_new(value, (long)vlen);
    rb_hash_aset(hp->request, f, v);
  } else {
    rb_str_cat(v, f == global_http_cookie ? "; " : ", ", 2);
    rb_str_cat(v, value, (long)vlen);
  }
}

static void request_method(puma_parser *hp, const char *at, size_t length)
{
  puma_http_parser *wrapper = (puma_http_parser *)hp;
  VALUE val = Qnil;

  switch (length) {
    case 3:
      if (memcmp(at, "GET", 3) == 0) val = global_method_get;
      else if (memcmp(at, "PUT", 3) == 0) val = global_method_put;
      break;
    case 4:
      if (memcmp(at, "POST", 4) == 0) val = global_method_post;
      else if (memcmp(at, "HEAD", 4) == 0) {
        val = global_method_head;
        wrapper->flags |= PUMA_FLAG_IS_HEAD;
      }
      break;
    case 5:
      if (memcmp(at, "PATCH", 5) == 0) val = global_method_patch;
      else if (memcmp(at, "TRACE", 5) == 0) val = global_method_trace;
      else if (memcmp(at, "QUERY", 5) == 0) val = global_method_query;
      break;
    case 6:
      if (memcmp(at, "DELETE", 6) == 0) val = global_method_delete;
      break;
    case 7:
      if (memcmp(at, "OPTIONS", 7) == 0) val = global_method_options;
      break;
    default:
      break;
  }

  if (NIL_P(val)) {
    val = rb_str_new(at, (long)length);
  }
  rb_hash_aset(hp->request, global_request_method, val);
}

static void request_uri(puma_parser *hp, const char *at, size_t length)
{
  puma_http_parser *wrapper = (puma_http_parser *)hp;
  VALUE val;

  VALIDATE_MAX_LENGTH(length, REQUEST_URI);
  validate_ascii(at, length);

  if (length > 23 && at == wrapper->last_path_ptr && length == wrapper->last_path_len &&
      !NIL_P(wrapper->last_path_val)) {
    val = rb_str_new_shared(wrapper->last_path_val);
  } else {
    val = rb_str_new(at, (long)length);
  }
  rb_hash_aset(hp->request, global_request_uri, val);
}

static void request_path(puma_parser *hp, const char *at, size_t length)
{
  puma_http_parser *wrapper = (puma_http_parser *)hp;
  VALUE val;

  VALIDATE_MAX_LENGTH(length, REQUEST_PATH);

  val = rb_str_new(at, (long)length);
  wrapper->last_path_ptr = at;
  wrapper->last_path_len = length;
  wrapper->last_path_val = val;
  rb_hash_aset(hp->request, global_request_path, val);
}

static void query_string(puma_parser *hp, const char *at, size_t length)
{
  VALUE val;

  VALIDATE_MAX_LENGTH(length, QUERY_STRING);

  val = rb_str_new(at, (long)length);
  rb_hash_aset(hp->request, global_query_string, val);
}

static void server_protocol(puma_parser *hp, const char *at, size_t length)
{
  puma_http_parser *wrapper = (puma_http_parser *)hp;
  VALUE val;

  if (length == 8 && memcmp(at, "HTTP/1.", 7) == 0) {
    if (at[7] == '1') {
      wrapper->flags |= PUMA_FLAG_IS_HTTP_11;
      val = global_proto_http11;
    } else if (at[7] == '0') {
      wrapper->flags |= PUMA_FLAG_IS_HTTP_10;
      val = global_proto_http10;
    } else {
      val = rb_str_new(at, (long)length);
    }
  } else {
    val = rb_str_new(at, (long)length);
  }
  rb_hash_aset(hp->request, global_server_protocol, val);
}

static void header_done(puma_parser *hp, const char *at, size_t length)
{
  if (length == 0) {
    hp->body = global_empty_bin_str;
  } else {
    hp->body = rb_str_new(at, (long)length);
  }
}

/*
 * Fast two-phase table/SWAR parser for complete origin-form HTTP/1.x requests.
 * Phase 1 scans and validates purely in C with zero Ruby mutations.
 * Returns:
 *   1 = complete valid request parsed & committed to hp->request
 *   0 = fallback needed (partial request, '*', absolute-URI, >64 headers, or error)
 *
 * When fast_status_out != NULL:
 *   0 = incomplete (valid prefix hit end-of-buffer before \r\n\r\n)
 *   1 = complete
 *   2 = need Ragel (valid '*' / absolute-URI / >64 headers)
 *   3 = syntax/limit error
 */
struct parsed_header {
  const char *name;
  size_t nlen;
  const char *val;
  size_t vlen;
};

enum fast_parse_status {
  FP_INCOMPLETE = 0,
  FP_COMPLETE   = 1,
  FP_NEED_RAGEL = 2,
  FP_ERROR      = 3
};

static enum fast_parse_status fast_parse_request(puma_http_parser *wrapper,
                                                 const char *data, size_t len,
                                                 int raise_on_host_err)
{
  const char *p = data;
  const char *pe = data + len;

  if (len == 0) return FP_INCOMPLETE;

  /* 1. Method: 1..20 valid method chars followed by ' ' */
  const char *method_start = p;
  while (p < pe && method_char_table[(unsigned char)*p]) {
    p++;
  }
  size_t method_len = (size_t)(p - method_start);
  if (p == pe) return method_len <= 20 ? FP_INCOMPLETE : FP_ERROR;
  if (method_len == 0 || method_len > 20 || *p != ' ') return FP_ERROR;
  p++; /* skip ' ' */

  /* 2. Request-URI: origin-form starting with '/' */
  if (p == pe) return FP_INCOMPLETE;
  if (*p != '/') {
    /* '*' or absolute-URI -> let Ragel handle */
    if (*p == '*' || (*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z') ||
        (*p >= '0' && *p <= '9') || *p == '+' || *p == '-' || *p == '.' || *p == ':') {
      return FP_NEED_RAGEL;
    }
    return FP_ERROR;
  }

  const char *uri_start = p;
  while (p < pe && path_char_table[(unsigned char)*p]) {
    p++;
  }
  if (p == pe) return FP_INCOMPLETE;

  const char *path_end = p;
  const char *query_start = NULL;
  const char *query_end = NULL;

  if (*p == '?') {
    p++;
    query_start = p;
    while (p < pe && query_char_table[(unsigned char)*p]) {
      p++;
    }
    if (p == pe) return FP_INCOMPLETE;
    query_end = p;
  }

  if (*p != ' ') {
    /* High byte (>= 0x80) needs Ragel + validate_ascii for exact error message */
    if ((unsigned char)*p >= 0x80) return FP_NEED_RAGEL;
    return FP_ERROR;
  }
  const char *uri_end = p;
  p++; /* skip ' ' */

  /* Check URI / path / query limits before committing */
  size_t uri_len = (size_t)(uri_end - uri_start);
  size_t path_len = (size_t)(path_end - uri_start);
  size_t query_len = query_start ? (size_t)(query_end - query_start) : 0;
  if (uri_len > MAX_REQUEST_URI_LENGTH || path_len > MAX_REQUEST_PATH_LENGTH ||
      (query_start && query_len > MAX_QUERY_STRING_LENGTH)) {
    return FP_NEED_RAGEL;
  }

  /* 3. Server-Protocol: "HTTP/" digit "." digit "\r\n" */
  if ((size_t)(pe - p) < 10) {
    /* Check prefix validity to distinguish incomplete vs immediate error */
    static const char http_pfx[] = "HTTP/";
    size_t rem = (size_t)(pe - p);
    for (size_t i = 0; i < rem; i++) {
      unsigned char c = (unsigned char)p[i];
      if (i < 5) {
        if (c != (unsigned char)http_pfx[i]) return FP_ERROR;
      } else if (i == 5 || i == 7) {
        if (c < '0' || c > '9') return FP_ERROR;
      } else if (i == 6) {
        if (c != '.') return FP_ERROR;
      } else if (i == 8) {
        if (c != '\r') return FP_ERROR;
      } else if (i == 9) {
        if (c != '\n') return FP_ERROR;
      }
    }
    return FP_INCOMPLETE;
  }

  if (memcmp(p, "HTTP/", 5) != 0 ||
      p[5] < '0' || p[5] > '9' || p[6] != '.' ||
      p[7] < '0' || p[7] > '9' ||
      p[8] != '\r' || p[9] != '\n') {
    return FP_ERROR;
  }
  const char *proto_start = p;
  p += 10;

  /* 4. Headers loop */
  struct parsed_header hdrs[PUMA_FAST_MAX_HEADERS];
  size_t nhdrs = 0;
  int seen_host = 0;

  for (;;) {
    if (p == pe) return FP_INCOMPLETE;
    if (*p == '\r') {
      if (p + 1 == pe) return FP_INCOMPLETE;
      if (p[1] != '\n') return FP_ERROR;
      p += 2;
      break;
    }

    if (nhdrs >= PUMA_FAST_MAX_HEADERS) {
      return FP_NEED_RAGEL;
    }

    const char *fname_start = p;
    while (p < pe && token_char_table[(unsigned char)*p]) {
      p++;
    }
    if (p == pe) return FP_INCOMPLETE;
    size_t flen = (size_t)(p - fname_start);
    if (flen == 0 || *p != ':') return FP_ERROR;
    if (flen > MAX_FIELD_NAME_LENGTH) return FP_NEED_RAGEL;
    p++; /* skip ':' */

    while (p < pe && *p == ' ') p++;
    if (p == pe) return FP_INCOMPLETE;

    const char *fval_start = p;
    /* SWAR 8-byte scan for printable ASCII 0x20..0x7E */
    while ((size_t)(pe - p) >= 8) {
      uint64_t w;
      memcpy(&w, p, 8);
      if (((w & 0x8080808080808080ULL) |
           ((w - 0x2020202020202020ULL) & ~w & 0x8080808080808080ULL) |
           ((w + 0x0101010101010101ULL) & 0x8080808080808080ULL)) != 0) {
        break;
      }
      p += 8;
    }
    while (p < pe) {
      unsigned char c = (unsigned char)*p;
      if (c == '\r') break;
      if ((c < 0x20 && c != '\t') || c == 0x7F) return FP_ERROR;
      p++;
    }
    if (p == pe) return FP_INCOMPLETE;
    const char *fval_end = p;
    if (p + 1 == pe) return FP_INCOMPLETE;
    if (p[1] != '\n') return FP_ERROR;
    p += 2;

    size_t vlen = (size_t)(fval_end - fval_start);
    if (vlen > MAX_FIELD_VALUE_LENGTH) return FP_NEED_RAGEL;

    /* Pre-check Host validity in Phase 1 if caller wants clean :parse_error without mutating env */
    if (!raise_on_host_err && flen == 4 && field_name_eql("HOST", fname_start, 4)) {
      if (seen_host) return FP_ERROR;
      seen_host = 1;
      const char *vs = fval_start;
      size_t vl = vlen;
      while (vl > 0 && is_ows(vs[vl - 1])) vl--;
      while (vl > 0 && is_ows(vs[0])) { vl--; vs++; }
      if (vl > 0 && !(wrapper->host_cache && vl == wrapper->host_cache_len &&
                      memcmp(vs, wrapper->host_cache, vl) == 0)) {
        size_t nl, po, pl;
        int hc;
        if (!validate_and_split_host(vs, vl, &nl, &hc, &po, &pl)) {
          return FP_ERROR;
        }
      }
    }

    hdrs[nhdrs].name = fname_start;
    hdrs[nhdrs].nlen = flen;
    hdrs[nhdrs].val = fval_start;
    hdrs[nhdrs].vlen = vlen;
    nhdrs++;
  }

  size_t parsed_bytes = (size_t)(p - data);
  if (parsed_bytes > MAX_HEADER_LENGTH) {
    return FP_NEED_RAGEL;
  }

  /* Phase 2: Commit parsed request to hp->request */
  puma_parser *hp = &wrapper->parser;
  request_method(hp, method_start, method_len);
  request_path(hp, uri_start, path_len);
  if (query_start) {
    query_string(hp, query_start, query_len);
  }
  /* Already verified ASCII in Phase 1, skip rescanning URI */
  {
    VALUE uval;
    if (!query_start && uri_len > 23 && !NIL_P(wrapper->last_path_val)) {
      uval = rb_str_new_shared(wrapper->last_path_val);
    } else {
      uval = rb_str_new(uri_start, (long)uri_len);
    }
    rb_hash_aset(hp->request, global_request_uri, uval);
  }
  server_protocol(hp, proto_start, 8);

  for (size_t i = 0; i < nhdrs; i++) {
    http_field(hp, hdrs[i].name, hdrs[i].nlen, hdrs[i].val, hdrs[i].vlen);
  }

  hp->body_start = parsed_bytes;
  hp->nread = parsed_bytes;
  hp->cs = 44; /* puma_parser_first_final */
  header_done(hp, p, (size_t)(pe - p));

  return FP_COMPLETE;
}

static void HttpParser_mark(void *ptr)
{
  puma_http_parser *wrapper = (puma_http_parser *)ptr;
  rb_gc_mark_movable(wrapper->parser.request);
  rb_gc_mark_movable(wrapper->parser.body);
  rb_gc_mark_movable(wrapper->host_name);
  rb_gc_mark_movable(wrapper->host_port);
  rb_gc_mark_movable(wrapper->cached_host_name);
  rb_gc_mark_movable(wrapper->cached_host_port);
  rb_gc_mark_movable(wrapper->cached_host_val);
  rb_gc_mark_movable(wrapper->last_read_buf);
  rb_gc_mark_movable(wrapper->last_path_val);
}

static void HttpParser_free(void *ptr)
{
  puma_http_parser *wrapper = (puma_http_parser *)ptr;
  if (wrapper->host_cache) {
    xfree(wrapper->host_cache);
    wrapper->host_cache = NULL;
  }
  if (wrapper->read_buf) {
    xfree(wrapper->read_buf);
    wrapper->read_buf = NULL;
  }
  xfree(wrapper);
}

static size_t HttpParser_size(const void *ptr)
{
  const puma_http_parser *wrapper = (const puma_http_parser *)ptr;
  return sizeof(puma_http_parser) + wrapper->host_cache_cap + wrapper->read_buf_cap;
}

static void HttpParser_compact(void *ptr)
{
  puma_http_parser *wrapper = (puma_http_parser *)ptr;
  wrapper->parser.request = rb_gc_location(wrapper->parser.request);
  wrapper->parser.body = rb_gc_location(wrapper->parser.body);
  wrapper->host_name = rb_gc_location(wrapper->host_name);
  wrapper->host_port = rb_gc_location(wrapper->host_port);
  wrapper->cached_host_name = rb_gc_location(wrapper->cached_host_name);
  wrapper->cached_host_port = rb_gc_location(wrapper->cached_host_port);
  wrapper->cached_host_val = rb_gc_location(wrapper->cached_host_val);
  wrapper->last_read_buf = rb_gc_location(wrapper->last_read_buf);
  wrapper->last_path_val = rb_gc_location(wrapper->last_path_val);
}

static const rb_data_type_t HttpParser_data_type = {
  .wrap_struct_name = "Puma::HttpParser",
  .function = {
    .dmark = HttpParser_mark,
    .dfree = HttpParser_free,
    .dsize = HttpParser_size,
    .dcompact = HttpParser_compact,
  },
  .flags = RUBY_TYPED_FREE_IMMEDIATELY,
};

static inline void reset_wrapper_state(puma_http_parser *wrapper)
{
  puma_parser_init(&wrapper->parser);
  wrapper->parser.request = Qnil;
  wrapper->parser.body = global_empty_bin_str;
  wrapper->flags = 0;
  wrapper->host_name = Qnil;
  wrapper->host_port = Qnil;
  wrapper->last_read_buf = Qnil;
  wrapper->last_path_val = Qnil;
  wrapper->last_path_ptr = NULL;
  wrapper->last_path_len = 0;
}

static VALUE HttpParser_alloc(VALUE klass)
{
  puma_http_parser *wrapper = ALLOC_N(puma_http_parser, 1);
  memset(wrapper, 0, sizeof(puma_http_parser));

  wrapper->parser.http_field = http_field;
  wrapper->parser.request_method = request_method;
  wrapper->parser.request_uri = request_uri;
  wrapper->parser.request_path = request_path;
  wrapper->parser.query_string = query_string;
  wrapper->parser.server_protocol = server_protocol;
  wrapper->parser.header_done = header_done;
  wrapper->cached_host_name = Qnil;
  wrapper->cached_host_port = Qnil;
  wrapper->cached_host_val = Qnil;

  reset_wrapper_state(wrapper);

  return TypedData_Wrap_Struct(klass, &HttpParser_data_type, wrapper);
}

static inline puma_http_parser *HttpParser_unwrap(VALUE self)
{
  puma_http_parser *wrapper;
  TypedData_Get_Struct(self, puma_http_parser, &HttpParser_data_type, wrapper);
  if (wrapper == NULL) {
    rb_raise(rb_eArgError, "%s", "NULL http_parser found");
  }
  return wrapper;
}

static VALUE HttpParser_init(VALUE self)
{
  puma_http_parser *wrapper = HttpParser_unwrap(self);
  reset_wrapper_state(wrapper);
  return self;
}

static VALUE HttpParser_reset(VALUE self)
{
  puma_http_parser *wrapper = HttpParser_unwrap(self);
  reset_wrapper_state(wrapper);
  return Qnil;
}

static VALUE HttpParser_finish(VALUE self)
{
  puma_http_parser *wrapper = HttpParser_unwrap(self);
  puma_parser_finish(&wrapper->parser);
  return puma_parser_is_finished(&wrapper->parser) ? Qtrue : Qfalse;
}

static VALUE HttpParser_execute(VALUE self, VALUE req_hash, VALUE data, VALUE start)
{
  puma_http_parser *wrapper = HttpParser_unwrap(self);
  puma_parser *http = &wrapper->parser;
  int from = FIX2INT(start);
  const char *dptr = RSTRING_PTR(data);
  long dlen = RSTRING_LEN(data);

  if (from >= dlen) {
    rb_raise(eHttpParserError, "%s", "Requested start is after data buffer end.");
  }

  http->request = req_hash;

  /* Fast complete-request path when starting fresh at offset 0 */
  if (from == 0 && http->cs == 1) {
    enum fast_parse_status st = fast_parse_request(wrapper, dptr, (size_t)dlen, 1);
    if (st == FP_COMPLETE) {
      RB_GC_GUARD(data);
      return SIZET2NUM(puma_parser_nread(http));
    }
  }

  puma_parser_execute(http, dptr, (size_t)dlen, (size_t)from);
  RB_GC_GUARD(data);

  VALIDATE_MAX_LENGTH(puma_parser_nread(http), HEADER);

  if (puma_parser_has_error(http)) {
    rb_raise(eHttpParserError, "%s", "Invalid HTTP format, parsing fails. Are you trying to open an SSL connection to a non-SSL Puma?");
  }

  return SIZET2NUM(puma_parser_nread(http));
}

#if defined(HAVE_SYS_SOCKET_H) && defined(MSG_DONTWAIT)
static inline int is_plain_socket(VALUE io)
{
  if (!RB_TYPE_P(io, T_FILE)) return 0;
  VALUE klass = CLASS_OF(io);
  if (cTCPSocket == Qundef && rb_const_defined(rb_cObject, id_TCPSocket)) {
    cTCPSocket = rb_const_get(rb_cObject, id_TCPSocket);
  }
  if (klass == cTCPSocket) return 1;
  if (cUNIXSocket == Qundef && rb_const_defined(rb_cObject, id_UNIXSocket)) {
    cUNIXSocket = rb_const_get(rb_cObject, id_UNIXSocket);
  }
  if (klass == cUNIXSocket) return 1;
  return 0;
}
#endif

static inline int get_io_fd(VALUE io)
{
#ifdef HAVE_RB_IO_CLOSED_P
  if (RTEST(rb_io_closed_p(io))) return -1;
#endif
#ifdef HAVE_RB_IO_DESCRIPTOR
  return rb_io_descriptor(io);
#else
  rb_io_t *fptr;
  GetOpenFile(io, fptr);
  return fptr->fd;
#endif
}

/*
 * call-seq:
 *   parser.read_and_parse(io, env) -> true | String | :fallback | :wait_readable | :eof | :conn_reset | :parse_error
 *
 * Non-blocking direct recv + HTTP/1.1 parse fast path for plain TCPSocket/UNIXSocket.
 */
static VALUE HttpParser_read_and_parse(VALUE self, VALUE io, VALUE req_hash)
{
#if defined(HAVE_SYS_SOCKET_H) && defined(MSG_DONTWAIT)
  puma_http_parser *wrapper = HttpParser_unwrap(self);
  puma_parser *http = &wrapper->parser;

  if (!is_plain_socket(io) || http->cs != 1) {
    return sym_fallback;
  }

  int fd = get_io_fd(io);
  if (fd < 0) {
    return sym_fallback;
  }

#ifdef HAVE_RB_IO_READ_PENDING
  {
    rb_io_t *fptr;
    GetOpenFile(io, fptr);
    if (rb_io_read_pending(fptr)) {
      return sym_fallback;
    }
  }
#endif

  if (!wrapper->read_buf) {
    wrapper->read_buf = (char *)xmalloc(PUMA_READ_BUF_INIT_CAP);
    wrapper->read_buf_cap = PUMA_READ_BUF_INIT_CAP;
  }

  ssize_t n;
  do {
    n = recv(fd, wrapper->read_buf, wrapper->read_buf_cap, MSG_DONTWAIT);
  } while (n < 0 && errno == EINTR);

  if (n < 0) {
    int e = errno;
    if (e == EAGAIN || e == EWOULDBLOCK) {
      return sym_wait_readable;
    }
    if (e == ECONNRESET || e == EPIPE || e == ETIMEDOUT || e == ENOTCONN || e == EBADF) {
      return sym_conn_reset;
    }
    return sym_fallback;
  }

  if (n == 0) {
    return sym_eof;
  }

  http->request = req_hash;
  enum fast_parse_status st = fast_parse_request(wrapper, wrapper->read_buf, (size_t)n, 0);

  if (st == FP_COMPLETE) {
    return Qtrue;
  }

  if (st == FP_ERROR) {
    /* Save raw bytes for Client#parser_execute diagnostic error path */
    wrapper->last_read_buf = rb_str_new(wrapper->read_buf, (long)n);
    http->request = Qnil;
    return sym_parse_error;
  }

  /* FP_INCOMPLETE or FP_NEED_RAGEL ('*', absolute-URI, >64 headers, length/non-ASCII):
   * fast_parse_request has not mutated req_hash or parser state, so return the raw
   * bytes and let Client#try_to_finish run Ragel cleanly without double-parsing. */
  http->request = Qnil;
  return rb_str_new(wrapper->read_buf, (long)n);
#else
  (void)self; (void)io; (void)req_hash;
  return sym_fallback;
#endif
}

static VALUE HttpParser_flags(VALUE self)
{
  puma_http_parser *wrapper = HttpParser_unwrap(self);
  return UINT2NUM(wrapper->flags);
}

static VALUE HttpParser_host_name(VALUE self)
{
  puma_http_parser *wrapper = HttpParser_unwrap(self);
  return wrapper->host_name;
}

static VALUE HttpParser_host_port(VALUE self)
{
  puma_http_parser *wrapper = HttpParser_unwrap(self);
  return wrapper->host_port;
}

static VALUE HttpParser_last_read_buffer(VALUE self)
{
  puma_http_parser *wrapper = HttpParser_unwrap(self);
  return wrapper->last_read_buf;
}

static VALUE HttpParser_has_error(VALUE self)
{
  puma_http_parser *wrapper = HttpParser_unwrap(self);
  return puma_parser_has_error(&wrapper->parser) ? Qtrue : Qfalse;
}

static VALUE HttpParser_is_finished(VALUE self)
{
  puma_http_parser *wrapper = HttpParser_unwrap(self);
  return puma_parser_is_finished(&wrapper->parser) ? Qtrue : Qfalse;
}

static VALUE HttpParser_nread(VALUE self)
{
  puma_http_parser *wrapper = HttpParser_unwrap(self);
  return SIZET2NUM(wrapper->parser.nread);
}

static VALUE HttpParser_body(VALUE self)
{
  puma_http_parser *wrapper = HttpParser_unwrap(self);
  return wrapper->parser.body;
}

/* Pre-sized Hash duplication for @proto_env */
static int dup_env_i(VALUE key, VALUE val, VALUE arg)
{
  rb_hash_aset(arg, key, val);
  return ST_CONTINUE;
}

static VALUE HttpParser_s_dup_env(VALUE klass, VALUE proto_env)
{
  (void)klass;
  if (!RB_TYPE_P(proto_env, T_HASH)) {
    return rb_obj_dup(proto_env);
  }
#ifdef HAVE_RB_HASH_NEW_CAPA
  long sz = RHASH_SIZE(proto_env) + 20;
  if (sz < 32) sz = 32;
  VALUE copy = rb_hash_new_capa(sz);
  rb_hash_foreach(proto_env, dup_env_i, copy);
  return copy;
#else
  return rb_obj_dup(proto_env);
#endif
}

/* Fast peer IP lookup via getpeername + inet_ntop, stripping ::ffff: IPv4-mapped IPv6 */
static VALUE HttpParser_s_peerip(VALUE klass, VALUE io)
{
  (void)klass;
#if defined(HAVE_SYS_SOCKET_H) && defined(HAVE_NETINET_IN_H) && defined(HAVE_ARPA_INET_H)
  if (!RB_TYPE_P(io, T_FILE)) return Qnil;
  int fd = get_io_fd(io);
  if (fd < 0) return Qnil;

  struct sockaddr_storage ss;
  socklen_t slen = sizeof(ss);
  if (getpeername(fd, (struct sockaddr *)&ss, &slen) != 0) {
    return Qnil;
  }

  char buf[INET6_ADDRSTRLEN];
  if (ss.ss_family == AF_INET) {
    struct sockaddr_in *sin = (struct sockaddr_in *)&ss;
    if (sin->sin_addr.s_addr == htonl(INADDR_LOOPBACK)) {
      return global_ip_loopback_v4;
    }
    if (inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf)) != NULL) {
      return rb_utf8_str_new_cstr(buf);
    }
  } else if (ss.ss_family == AF_INET6) {
    struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)&ss;
    if (IN6_IS_ADDR_LOOPBACK(&sin6->sin6_addr)) {
      return global_ip_loopback_v6;
    }
    if (IN6_IS_ADDR_V4MAPPED(&sin6->sin6_addr)) {
      uint32_t v4addr;
      memcpy(&v4addr, &sin6->sin6_addr.s6_addr[12], 4);
      if (v4addr == htonl(INADDR_LOOPBACK)) {
        return global_ip_loopback_v4;
      }
      if (inet_ntop(AF_INET, &sin6->sin6_addr.s6_addr[12], buf, sizeof(buf)) != NULL) {
        return rb_utf8_str_new_cstr(buf);
      }
    } else {
      if (inet_ntop(AF_INET6, &sin6->sin6_addr, buf, sizeof(buf)) != NULL) {
        return rb_utf8_str_new_cstr(buf);
      }
    }
  }
#else
  (void)io;
#endif
  return Qnil;
}

#if defined(__linux__) && defined(HAVE_SYS_SOCKET_H) && defined(HAVE_NETINET_IN_H) && \
    defined(HAVE_NETINET_TCP_H) && defined(TCP_INFO)
/*
 * Zero-allocation Linux TCP_INFO check returning true when the TCP connection
 * is in TIME_WAIT (6), CLOSE (7), CLOSE_WAIT (8), LAST_ACK (9), or CLOSING (11),
 * false when open, or nil if the socket is closed/invalid or TCP_INFO fails.
 */
static VALUE HttpParser_s_closed_socket_p(VALUE klass, VALUE io)
{
  (void)klass;
  if (!RB_TYPE_P(io, T_FILE)) return Qnil;

  int fd = get_io_fd(io);
  if (fd < 0) return Qnil;

  uint8_t state = 0;
  socklen_t len = (socklen_t)sizeof(state);
  if (getsockopt(fd, IPPROTO_TCP, TCP_INFO, &state, &len) != 0) {
    if (errno != EINVAL) return Qnil;
    struct tcp_info info;
    len = (socklen_t)sizeof(info);
    if (getsockopt(fd, IPPROTO_TCP, TCP_INFO, &info, &len) != 0 || len < 1) {
      return Qnil;
    }
    state = info.tcpi_state;
  } else if (len < 1) {
    return Qnil;
  }

  /* Linux TCP states: TIME_WAIT=6, CLOSE=7, CLOSE_WAIT=8, LAST_ACK=9, CLOSING=11 */
  return ((state >= 6 && state <= 9) || state == 11) ? Qtrue : Qfalse;
}
#endif

static VALUE Puma_enable_child_subreaper(VALUE self)
{
  (void)self;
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
void Init_response_io(VALUE mod);
void Init_native_selector(VALUE mod);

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

  DEF_GLOBAL(&global_method_get, "GET");
  DEF_GLOBAL(&global_method_post, "POST");
  DEF_GLOBAL(&global_method_put, "PUT");
  DEF_GLOBAL(&global_method_delete, "DELETE");
  DEF_GLOBAL(&global_method_head, "HEAD");
  DEF_GLOBAL(&global_method_options, "OPTIONS");
  DEF_GLOBAL(&global_method_patch, "PATCH");
  DEF_GLOBAL(&global_method_trace, "TRACE");
  DEF_GLOBAL(&global_method_query, "QUERY");

  DEF_GLOBAL(&global_proto_http11, "HTTP/1.1");
  DEF_GLOBAL(&global_proto_http10, "HTTP/1.0");

  global_empty_bin_str = rb_obj_freeze(rb_str_new("", 0));
  rb_gc_register_mark_object(global_empty_bin_str);
  DEF_GLOBAL(&global_empty_utf8_str, "");
  DEF_GLOBAL(&global_ip_loopback_v4, "127.0.0.1");
  DEF_GLOBAL(&global_ip_loopback_v6, "::1");

  sym_fallback      = ID2SYM(rb_intern("fallback"));
#if defined(HAVE_SYS_SOCKET_H) && defined(MSG_DONTWAIT)
  sym_wait_readable = ID2SYM(rb_intern("wait_readable"));
  sym_eof           = ID2SYM(rb_intern("eof"));
  sym_conn_reset    = ID2SYM(rb_intern("conn_reset"));
  sym_parse_error   = ID2SYM(rb_intern("parse_error"));

  id_TCPSocket  = rb_intern("TCPSocket");
  id_UNIXSocket = rb_intern("UNIXSocket");
  rb_global_variable(&cTCPSocket);
  rb_global_variable(&cUNIXSocket);
#endif

  rb_global_variable(&eHttpParserError);
  eHttpParserError = rb_define_class_under(mPuma, "HttpParserError", rb_eStandardError);

  /* Metadata bitmask constants */
  rb_define_const(cHttpParser, "FLAG_HAS_UNDERSCORE",        UINT2NUM(PUMA_FLAG_HAS_UNDERSCORE));
  rb_define_const(cHttpParser, "FLAG_HAS_CONTENT_LENGTH",    UINT2NUM(PUMA_FLAG_HAS_CONTENT_LENGTH));
  rb_define_const(cHttpParser, "FLAG_HAS_TRANSFER_ENCODING", UINT2NUM(PUMA_FLAG_HAS_TRANSFER_ENCODING));
  rb_define_const(cHttpParser, "FLAG_HAS_EXPECT",            UINT2NUM(PUMA_FLAG_HAS_EXPECT));
  rb_define_const(cHttpParser, "FLAG_HAS_CONNECTION",        UINT2NUM(PUMA_FLAG_HAS_CONNECTION));
  rb_define_const(cHttpParser, "FLAG_CONN_CLOSE",            UINT2NUM(PUMA_FLAG_CONN_CLOSE));
  rb_define_const(cHttpParser, "FLAG_CONN_KEEP_ALIVE",       UINT2NUM(PUMA_FLAG_CONN_KEEP_ALIVE));
  rb_define_const(cHttpParser, "FLAG_HAS_HOST",              UINT2NUM(PUMA_FLAG_HAS_HOST));
  rb_define_const(cHttpParser, "FLAG_HAS_PROXY_HTTPS",       UINT2NUM(PUMA_FLAG_HAS_PROXY_HTTPS));
  rb_define_const(cHttpParser, "FLAG_IS_HTTP_11",            UINT2NUM(PUMA_FLAG_IS_HTTP_11));
  rb_define_const(cHttpParser, "FLAG_IS_HTTP_10",            UINT2NUM(PUMA_FLAG_IS_HTTP_10));
  rb_define_const(cHttpParser, "FLAG_IS_HEAD",               UINT2NUM(PUMA_FLAG_IS_HEAD));

  rb_define_singleton_method(mPuma, "enable_child_subreaper", Puma_enable_child_subreaper, 0);

  rb_define_singleton_method(cHttpParser, "dup_env", HttpParser_s_dup_env, 1);
  rb_define_singleton_method(cHttpParser, "peerip", HttpParser_s_peerip, 1);
#if defined(__linux__) && defined(HAVE_SYS_SOCKET_H) && defined(HAVE_NETINET_IN_H) && \
    defined(HAVE_NETINET_TCP_H) && defined(TCP_INFO)
  rb_define_singleton_method(cHttpParser, "closed_socket?", HttpParser_s_closed_socket_p, 1);
#endif

  rb_define_alloc_func(cHttpParser, HttpParser_alloc);
  rb_define_method(cHttpParser, "initialize", HttpParser_init, 0);
  rb_define_method(cHttpParser, "reset", HttpParser_reset, 0);
  rb_define_method(cHttpParser, "finish", HttpParser_finish, 0);
  rb_define_method(cHttpParser, "execute", HttpParser_execute, 3);
  rb_define_method(cHttpParser, "read_and_parse", HttpParser_read_and_parse, 2);
  rb_define_method(cHttpParser, "flags", HttpParser_flags, 0);
  rb_define_method(cHttpParser, "host_name", HttpParser_host_name, 0);
  rb_define_method(cHttpParser, "host_port", HttpParser_host_port, 0);
  rb_define_method(cHttpParser, "last_read_buffer", HttpParser_last_read_buffer, 0);
  rb_define_method(cHttpParser, "error?", HttpParser_has_error, 0);
  rb_define_method(cHttpParser, "finished?", HttpParser_is_finished, 0);
  rb_define_method(cHttpParser, "nread", HttpParser_nread, 0);
  rb_define_method(cHttpParser, "body", HttpParser_body, 0);

  init_tables();
  init_common_fields();

  Init_response_io(mPuma);
  Init_native_selector(mPuma);

#ifdef HAVE_OPENSSL_BIO_H
  Init_mini_ssl(mPuma);
#endif
}
