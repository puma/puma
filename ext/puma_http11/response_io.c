/**
 * Fast C-backed Puma::IOBuffer, HTTP/1.1 response header formatter, and
 * non-blocking scatter-gather sendmsg writer.
 */

#include "ruby.h"
#include "ruby/encoding.h"
#include "ruby/io.h"
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <string.h>
#include <time.h>

#ifdef HAVE_SYS_SOCKET_H
#include <sys/socket.h>
#endif
#ifdef HAVE_SYS_UIO_H
#include <sys/uio.h>
#endif

#define IOBUF_INIT_CAP   4096
#define IOBUF_SHRINK_CAP 65536

/* Response header flags exposed as Puma::IOBuffer::RESP_* */
#define PUMA_RESP_HAS_CL     (1U << 0)
#define PUMA_RESP_HAS_TE     (1U << 1)
#define PUMA_RESP_HAS_CONN   (1U << 2)
#define PUMA_RESP_HAS_HIJACK (1U << 3)
#define PUMA_RESP_HAS_DATE   (1U << 4)

typedef struct {
  char *buf;
  size_t len;
  size_t cap;
  time_t date_sec;
  char date_hdr[40]; /* "date: Wed, 21 Oct 2015 07:28:00 GMT\r\n" = 37 bytes */
  VALUE last_content_length;
  VALUE last_hijack;
} puma_iobuf;

static ID id_to_i;
#if defined(HAVE_SENDMSG) && defined(HAVE_SYS_UIO_H) && defined(MSG_DONTWAIT)
static VALUE mPuma_ref;
static VALUE sym_partial;
static ID id_TCPSocket;
static ID id_UNIXSocket;
static ID id_ConnectionError;
static ID id_wait_writable;
static VALUE cTCPSocket_io = Qundef;
static VALUE cUNIXSocket_io = Qundef;
#endif

/*
 * key_lower_table[c]:
 *   0  => illegal header key byte (0x00..0x20, '"', (),/:;<=>?@[]{}\)
 *   >0 => lowercased ASCII byte
 */
static unsigned char key_lower_table[256];

/*
 * val_illegal_table[c]:
 *   0 => legal header value byte (0x09 HTAB, 0x20..0xFF)
 *   1 => illegal control byte (0x00..0x08, 0x0B..0x1F)
 *   2 => '\n' (0x0A, triggers multiline split)
 */
static unsigned char val_illegal_table[256];

static const char *const DAY_NAMES[7] = {
  "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"
};

static const char *const MON_NAMES[12] = {
  "Jan", "Feb", "Mar", "Apr", "May", "Jun",
  "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"
};

static void init_response_tables(void)
{
  unsigned i;
  for (i = 0; i < 256; i++) {
    /* Illegal key bytes: /[\x00-\x20"(),\/:;<=>?@\[\]{}\\]/ */
    if (i <= 0x20) {
      key_lower_table[i] = 0;
    } else {
      switch (i) {
        case '"': case '(': case ')': case ',': case '/':
        case ':': case ';': case '<': case '=': case '>':
        case '?': case '@': case '[': case '\\': case ']':
        case '{': case '}':
          key_lower_table[i] = 0;
          break;
        default:
          key_lower_table[i] = (i >= 'A' && i <= 'Z') ? (unsigned char)(i | 0x20) : (unsigned char)i;
          break;
      }
    }

    /* Illegal value bytes: /[\x00-\x08\x0A-\x1F]/ */
    if (i == '\n') {
      val_illegal_table[i] = 2;
    } else if (i < 0x20 && i != '\t') {
      val_illegal_table[i] = 1;
    } else {
      val_illegal_table[i] = 0;
    }
  }
}

static inline void iobuf_reserve(puma_iobuf *ib, size_t extra)
{
  if (extra > SIZE_MAX - ib->len) {
    rb_raise(rb_eArgError, "IOBuffer size overflow");
  }
  size_t needed = ib->len + extra;
  if (needed <= ib->cap) return;

  size_t new_cap = ib->cap ? ib->cap : IOBUF_INIT_CAP;
  while (new_cap < needed) {
    if (new_cap > (SIZE_MAX >> 1)) {
      new_cap = needed;
      break;
    }
    new_cap <<= 1;
  }
  ib->buf = (char *)xrealloc(ib->buf, new_cap);
  ib->cap = new_cap;
}

static inline void iobuf_append_bytes(puma_iobuf *ib, const char *src, size_t n)
{
  if (n == 0) return;
  iobuf_reserve(ib, n);
  memcpy(ib->buf + ib->len, src, n);
  ib->len += n;
}

static inline void iobuf_append_uint(puma_iobuf *ib, long long val)
{
  char tmp[32];
  char *p = tmp + sizeof(tmp);
  unsigned long long u;
  int neg = 0;

  if (val < 0) {
    neg = 1;
    u = (unsigned long long)(-(val + 1)) + 1ULL;
  } else {
    u = (unsigned long long)val;
  }

  do {
    *--p = (char)('0' + (u % 10));
    u /= 10;
  } while (u != 0);

  if (neg) *--p = '-';
  iobuf_append_bytes(ib, p, (size_t)((tmp + sizeof(tmp)) - p));
}

static inline void iobuf_reset_internal(puma_iobuf *ib)
{
  ib->len = 0;
  ib->last_content_length = Qnil;
  ib->last_hijack = Qnil;
  if (ib->cap > IOBUF_SHRINK_CAP) {
    ib->buf = (char *)xrealloc(ib->buf, IOBUF_SHRINK_CAP);
    ib->cap = IOBUF_SHRINK_CAP;
  }
}

/*
 * Fast scan of header value bytes:
 * Returns:
 *   0 = all bytes valid (no CTL, no '\n')
 *   1 = contains illegal CTL byte (and no '\n' seen before it; check has_nl if needed)
 *   2 = contains '\n' (needs multiline split)
 */
static inline int scan_header_value(const char *s, size_t len)
{
  const char *p = s;
  const char *pe = s + len;

  while ((size_t)(pe - p) >= 8) {
    uint64_t w;
    memcpy(&w, p, 8);
    /* Fast check: all 8 bytes >= 0x20 and < 0x80 */
    if (((w & 0x8080808080808080ULL) |
         ((w - 0x2020202020202020ULL) & ~w & 0x8080808080808080ULL)) != 0) {
      break;
    }
    p += 8;
  }

  int saw_bad = 0;
  while (p < pe) {
    unsigned char st = val_illegal_table[(unsigned char)*p];
    if (st == 2) return 2;
    if (st == 1) saw_bad = 1;
    p++;
  }
  return saw_bad;
}

static inline int has_any_illegal_val(const char *s, size_t len)
{
  size_t i = 0;
  while (i + 8 <= len) {
    uint64_t w;
    memcpy(&w, s + i, 8);
    if (((w & 0x8080808080808080ULL) |
         ((w - 0x2020202020202020ULL) & ~w & 0x8080808080808080ULL)) != 0) {
      break;
    }
    i += 8;
  }
  for (; i < len; i++) {
    if (val_illegal_table[(unsigned char)s[i]] != 0) return 1;
  }
  return 0;
}

static void format_date_header(puma_iobuf *ib, time_t now)
{
  struct tm tmbuf;
  struct tm *tm;
#ifdef HAVE_GMTIME_R
  tm = gmtime_r(&now, &tmbuf);
#else
  tm = gmtime(&now);
  if (tm) {
    tmbuf = *tm;
    tm = &tmbuf;
  }
#endif
  if (!tm) return;

  char *d = ib->date_hdr;
  /* "date: Wed, 21 Oct 2015 07:28:00 GMT\r\n" */
  memcpy(d, "date: ", 6);
  memcpy(d + 6, DAY_NAMES[tm->tm_wday % 7], 3);
  d[9]  = ',';
  d[10] = ' ';
  d[11] = (char)('0' + (tm->tm_mday / 10));
  d[12] = (char)('0' + (tm->tm_mday % 10));
  d[13] = ' ';
  memcpy(d + 14, MON_NAMES[tm->tm_mon % 12], 3);
  d[17] = ' ';
  int year = tm->tm_year + 1900;
  d[18] = (char)('0' + (year / 1000) % 10);
  d[19] = (char)('0' + (year / 100) % 10);
  d[20] = (char)('0' + (year / 10) % 10);
  d[21] = (char)('0' + (year % 10));
  d[22] = ' ';
  d[23] = (char)('0' + (tm->tm_hour / 10));
  d[24] = (char)('0' + (tm->tm_hour % 10));
  d[25] = ':';
  d[26] = (char)('0' + (tm->tm_min / 10));
  d[27] = (char)('0' + (tm->tm_min % 10));
  d[28] = ':';
  d[29] = (char)('0' + (tm->tm_sec / 10));
  d[30] = (char)('0' + (tm->tm_sec % 10));
  memcpy(d + 31, " GMT\r\n", 6);
  ib->date_sec = now;
}

static void emit_multiline_value(puma_iobuf *ib, const char *lkey, size_t klen,
                                 const char *vptr, size_t vlen)
{
  /* Match Ruby String#split("\n"): trailing empty fields after trailing '\n' are dropped */
  while (vlen > 0 && vptr[vlen - 1] == '\n') {
    vlen--;
  }
  if (vlen == 0) return;

  size_t pos = 0;
  while (pos <= vlen) {
    const char *nl = (const char *)memchr(vptr + pos, '\n', vlen - pos);
    size_t seg_end = nl ? (size_t)(nl - vptr) : vlen;
    size_t seg_len = seg_end - pos;

    if (!has_any_illegal_val(vptr + pos, seg_len)) {
      iobuf_reserve(ib, klen + 2 + seg_len + 2);
      memcpy(ib->buf + ib->len, lkey, klen);
      ib->len += klen;
      ib->buf[ib->len++] = ':';
      ib->buf[ib->len++] = ' ';
      if (seg_len > 0) {
        memcpy(ib->buf + ib->len, vptr + pos, seg_len);
        ib->len += seg_len;
      }
      ib->buf[ib->len++] = '\r';
      ib->buf[ib->len++] = '\n';
    }

    if (!nl) break;
    pos = seg_end + 1;
  }
}

struct write_hdr_ctx {
  puma_iobuf *ib;
  uint32_t flags;
  int fallback;
};

static int write_header_foreach_i(VALUE k, VALUE vs, VALUE arg)
{
  struct write_hdr_ctx *ctx = (struct write_hdr_ctx *)arg;
  puma_iobuf *ib = ctx->ib;

  if (!RB_TYPE_P(k, T_STRING)) {
    ctx->fallback = 1;
    return ST_STOP;
  }

  const char *kptr = RSTRING_PTR(k);
  size_t klen = (size_t)RSTRING_LEN(k);
  size_t key_pos = ib->len;

  iobuf_reserve(ib, klen + 4);
  char *kdst = ib->buf + key_pos;
  for (size_t i = 0; i < klen; i++) {
    unsigned char lc = key_lower_table[(unsigned char)kptr[i]];
    if (lc == 0) {
      /* Illegal header key -> skip */
      return ST_CONTINUE;
    }
    kdst[i] = (char)lc;
  }

  /* Special & banned header dispatch on lowercased key bytes at kdst */
  switch (klen) {
    case 4:
      if (memcmp(kdst, "date", 4) == 0) {
        ctx->flags |= PUMA_RESP_HAS_DATE;
      }
      break;
    case 6:
      if (memcmp(kdst, "status", 6) == 0) {
        return ST_CONTINUE;
      }
      break;
    case 10:
      if (memcmp(kdst, "connection", 10) == 0) {
        ctx->flags |= PUMA_RESP_HAS_CONN;
      }
      break;
    case 11:
      if (memcmp(kdst, "rack.hijack", 11) == 0) {
        ib->last_hijack = vs;
        ctx->flags |= PUMA_RESP_HAS_HIJACK;
        return ST_CONTINUE;
      }
      break;
    case 14:
      if (memcmp(kdst, "content-length", 14) == 0) {
        /* Do NOT emit content-length inline; record value for finish_headers */
        if (RB_TYPE_P(vs, T_STRING)) {
          if (has_any_illegal_val(RSTRING_PTR(vs), (size_t)RSTRING_LEN(vs))) {
            return ST_CONTINUE;
          }
          ib->last_content_length = rb_str_to_inum(vs, 10, Qfalse);
        } else if (FIXNUM_P(vs)) {
          ib->last_content_length = vs;
        } else if (NIL_P(vs)) {
          ib->last_content_length = Qnil;
        } else {
          VALUE s = rb_obj_as_string(vs);
          if (has_any_illegal_val(RSTRING_PTR(s), (size_t)RSTRING_LEN(s))) {
            return ST_CONTINUE;
          }
          ib->last_content_length = rb_funcall(vs, id_to_i, 0);
        }
        ctx->flags |= PUMA_RESP_HAS_CL;
        return ST_CONTINUE;
      }
      break;
    case 17:
      if (memcmp(kdst, "transfer-encoding", 17) == 0) {
        ctx->flags |= PUMA_RESP_HAS_TE;
        ib->last_content_length = Qnil;
      }
      break;
    default:
      break;
  }

  if (klen >= 5 && memcmp(kdst, "rack.", 5) == 0) {
    return ST_CONTINUE;
  }

  /* Fast path: String value */
  if (RB_TYPE_P(vs, T_STRING)) {
    const char *vptr = RSTRING_PTR(vs);
    size_t vlen = (size_t)RSTRING_LEN(vs);
    if (vlen == 0) {
      ib->len = key_pos + klen;
      ib->buf[ib->len++] = ':';
      ib->buf[ib->len++] = ' ';
      ib->buf[ib->len++] = '\r';
      ib->buf[ib->len++] = '\n';
      return ST_CONTINUE;
    }

    int scan = scan_header_value(vptr, vlen);
    if (scan == 0) {
      iobuf_reserve(ib, klen + 2 + vlen + 2);
      ib->len = key_pos + klen;
      ib->buf[ib->len++] = ':';
      ib->buf[ib->len++] = ' ';
      memcpy(ib->buf + ib->len, vptr, vlen);
      ib->len += vlen;
      ib->buf[ib->len++] = '\r';
      ib->buf[ib->len++] = '\n';
      return ST_CONTINUE;
    }
    if (scan == 1) {
      /* Illegal CTL byte without '\n' -> skip header */
      return ST_CONTINUE;
    }

    /* scan == 2: multiline value containing '\n' */
    char stack_key[256];
    VALUE kbuf_val = 0;
    char *kcopy = klen <= sizeof(stack_key) ? stack_key : ALLOCV_N(char, kbuf_val, klen);
    memcpy(kcopy, ib->buf + key_pos, klen);
    emit_multiline_value(ib, kcopy, klen, vptr, vlen);
    if (kbuf_val) ALLOCV_END(kbuf_val);
    return ST_CONTINUE;
  }

  /* Array value (e.g. Rack 3 Set-Cookie array) */
  if (RB_TYPE_P(vs, T_ARRAY)) {
    long alen = RARRAY_LEN(vs);
    if (alen == 0) {
      /* Match Ruby fallback: [].to_s => "[]" */
      iobuf_reserve(ib, klen + 6);
      ib->len = key_pos + klen;
      ib->buf[ib->len++] = ':';
      ib->buf[ib->len++] = ' ';
      ib->buf[ib->len++] = '[';
      ib->buf[ib->len++] = ']';
      ib->buf[ib->len++] = '\r';
      ib->buf[ib->len++] = '\n';
      return ST_CONTINUE;
    }

    char stack_key[256];
    VALUE kbuf_val = 0;
    char *kcopy = klen <= sizeof(stack_key) ? stack_key : ALLOCV_N(char, kbuf_val, klen);
    memcpy(kcopy, ib->buf + key_pos, klen);

    for (long i = 0; i < alen; i++) {
      VALUE el = RARRAY_AREF(vs, i);
      VALUE s = RB_TYPE_P(el, T_STRING) ? el : rb_obj_as_string(el);
      const char *vptr = RSTRING_PTR(s);
      size_t vlen = (size_t)RSTRING_LEN(s);
      if (has_any_illegal_val(vptr, vlen)) continue;
      iobuf_reserve(ib, klen + 2 + vlen + 2);
      memcpy(ib->buf + ib->len, kcopy, klen);
      ib->len += klen;
      ib->buf[ib->len++] = ':';
      ib->buf[ib->len++] = ' ';
      if (vlen > 0) {
        memcpy(ib->buf + ib->len, vptr, vlen);
        ib->len += vlen;
      }
      ib->buf[ib->len++] = '\r';
      ib->buf[ib->len++] = '\n';
      RB_GC_GUARD(s);
    }

    if (kbuf_val) ALLOCV_END(kbuf_val);
    return ST_CONTINUE;
  }

  /* nil or other object responding to to_s */
  if (NIL_P(vs)) {
    ib->len = key_pos + klen;
    ib->buf[ib->len++] = ':';
    ib->buf[ib->len++] = ' ';
    ib->buf[ib->len++] = '\r';
    ib->buf[ib->len++] = '\n';
    return ST_CONTINUE;
  }

  {
    VALUE s = rb_obj_as_string(vs);
    const char *vptr = RSTRING_PTR(s);
    size_t vlen = (size_t)RSTRING_LEN(s);
    if (vlen == 0) {
      ib->len = key_pos + klen;
      ib->buf[ib->len++] = ':';
      ib->buf[ib->len++] = ' ';
      ib->buf[ib->len++] = '\r';
      ib->buf[ib->len++] = '\n';
    } else {
      char stack_key[256];
      VALUE kbuf_val = 0;
      char *kcopy = klen <= sizeof(stack_key) ? stack_key : ALLOCV_N(char, kbuf_val, klen);
      memcpy(kcopy, ib->buf + key_pos, klen);
      emit_multiline_value(ib, kcopy, klen, vptr, vlen);
      if (kbuf_val) ALLOCV_END(kbuf_val);
    }
    RB_GC_GUARD(s);
  }
  return ST_CONTINUE;
}

static void IOBuffer_mark(void *ptr)
{
  puma_iobuf *ib = (puma_iobuf *)ptr;
  rb_gc_mark_movable(ib->last_content_length);
  rb_gc_mark_movable(ib->last_hijack);
}

static void IOBuffer_free(void *ptr)
{
  puma_iobuf *ib = (puma_iobuf *)ptr;
  if (ib->buf) {
    xfree(ib->buf);
    ib->buf = NULL;
  }
  xfree(ib);
}

static size_t IOBuffer_size(const void *ptr)
{
  const puma_iobuf *ib = (const puma_iobuf *)ptr;
  return sizeof(puma_iobuf) + ib->cap;
}

static void IOBuffer_compact(void *ptr)
{
  puma_iobuf *ib = (puma_iobuf *)ptr;
  ib->last_content_length = rb_gc_location(ib->last_content_length);
  ib->last_hijack = rb_gc_location(ib->last_hijack);
}

static const rb_data_type_t IOBuffer_data_type = {
  .wrap_struct_name = "Puma::IOBuffer",
  .function = {
    .dmark = IOBuffer_mark,
    .dfree = IOBuffer_free,
    .dsize = IOBuffer_size,
    .dcompact = IOBuffer_compact,
  },
  .flags = RUBY_TYPED_FREE_IMMEDIATELY,
};

static inline puma_iobuf *IOBuffer_unwrap(VALUE self)
{
  puma_iobuf *ib;
  TypedData_Get_Struct(self, puma_iobuf, &IOBuffer_data_type, ib);
  return ib;
}

static VALUE IOBuffer_alloc(VALUE klass)
{
  puma_iobuf *ib = ALLOC_N(puma_iobuf, 1);
  memset(ib, 0, sizeof(puma_iobuf));
  ib->last_content_length = Qnil;
  ib->last_hijack = Qnil;
  ib->date_sec = (time_t)-1;
  return TypedData_Wrap_Struct(klass, &IOBuffer_data_type, ib);
}

static VALUE IOBuffer_init(VALUE self)
{
  return self;
}

static VALUE IOBuffer_lshift(VALUE self, VALUE str)
{
  puma_iobuf *ib = IOBuffer_unwrap(self);
  VALUE s = RB_TYPE_P(str, T_STRING) ? str : rb_obj_as_string(str);
  iobuf_append_bytes(ib, RSTRING_PTR(s), (size_t)RSTRING_LEN(s));
  RB_GC_GUARD(s);
  return self;
}

static inline char *format_hex_size(char *buf_end, size_t n)
{
  static const char hex_digits[] = "0123456789abcdef";
  char *p = buf_end;
  do {
    *--p = hex_digits[n & 0xF];
    n >>= 4;
  } while (n != 0);
  return p;
}

static VALUE IOBuffer_write(int argc, VALUE *argv, VALUE self)
{
  puma_iobuf *ib = IOBuffer_unwrap(self);
  if (argc > 1) {
    size_t total = 0;
    int all_str = 1;
    for (int i = 0; i < argc; i++) {
      if (!RB_TYPE_P(argv[i], T_STRING)) {
        all_str = 0;
        break;
      }
      size_t n = (size_t)RSTRING_LEN(argv[i]);
      if (n > SIZE_MAX - total) {
        rb_raise(rb_eArgError, "IOBuffer size overflow");
      }
      total += n;
    }
    if (all_str) {
      if (total > 0) {
        iobuf_reserve(ib, total);
        char *dst = ib->buf + ib->len;
        for (int i = 0; i < argc; i++) {
          size_t n = (size_t)RSTRING_LEN(argv[i]);
          if (n > 0) {
            memcpy(dst, RSTRING_PTR(argv[i]), n);
            dst += n;
          }
        }
        ib->len += total;
      }
      return SIZET2NUM(total);
    }
  }

  size_t total = 0;
  for (int i = 0; i < argc; i++) {
    VALUE s = RB_TYPE_P(argv[i], T_STRING) ? argv[i] : rb_obj_as_string(argv[i]);
    size_t n = (size_t)RSTRING_LEN(s);
    iobuf_append_bytes(ib, RSTRING_PTR(s), n);
    total += n;
    RB_GC_GUARD(s);
  }
  return SIZET2NUM(total);
}

static VALUE IOBuffer_size_m(VALUE self)
{
  puma_iobuf *ib = IOBuffer_unwrap(self);
  return SIZET2NUM(ib->len);
}

static VALUE IOBuffer_empty_p(VALUE self)
{
  puma_iobuf *ib = IOBuffer_unwrap(self);
  return ib->len == 0 ? Qtrue : Qfalse;
}

static VALUE IOBuffer_reset(VALUE self)
{
  puma_iobuf *ib = IOBuffer_unwrap(self);
  iobuf_reset_internal(ib);
  return INT2FIX(0);
}

static VALUE IOBuffer_to_s(VALUE self)
{
  puma_iobuf *ib = IOBuffer_unwrap(self);
  return rb_str_new(ib->buf ? ib->buf : "", (long)ib->len);
}

static VALUE IOBuffer_read_and_reset(VALUE self)
{
  puma_iobuf *ib = IOBuffer_unwrap(self);
  VALUE str = rb_str_new(ib->buf ? ib->buf : "", (long)ib->len);
  iobuf_reset_internal(ib);
  return str;
}

static VALUE IOBuffer_read_and_reset_with(VALUE self, VALUE extra)
{
  puma_iobuf *ib = IOBuffer_unwrap(self);
  VALUE s = RB_TYPE_P(extra, T_STRING) ? extra : rb_obj_as_string(extra);
  size_t hlen = ib->len;
  size_t elen = (size_t)RSTRING_LEN(s);
  if (elen > SIZE_MAX - hlen || hlen + elen > (size_t)LONG_MAX) {
    rb_raise(rb_eArgError, "IOBuffer size overflow");
  }
  size_t total = hlen + elen;
  VALUE str = rb_str_buf_new((long)total);
  char *dst = RSTRING_PTR(str);
  if (hlen > 0) {
    memcpy(dst, ib->buf, hlen);
  }
  if (elen > 0) {
    memcpy(dst + hlen, RSTRING_PTR(s), elen);
  }
  rb_str_set_len(str, (long)total);
  iobuf_reset_internal(ib);
  RB_GC_GUARD(s);
  RB_GC_GUARD(self);
  return str;
}

static VALUE IOBuffer_array_body_bytesize(VALUE self, VALUE ary)
{
  (void)self;
  if (!RB_TYPE_P(ary, T_ARRAY)) return Qnil;

  long alen = RARRAY_LEN(ary);
  const VALUE *ptr = RARRAY_CONST_PTR(ary);
  size_t total = 0;

  for (long i = 0; i < alen; i++) {
    VALUE el = ptr[i];
    if (!RB_TYPE_P(el, T_STRING) || CLASS_OF(el) != rb_cString) {
      return Qnil;
    }
    size_t slen = (size_t)RSTRING_LEN(el);
    if (slen > SIZE_MAX - total) return Qnil;
    total += slen;
  }

  return SIZET2NUM(total);
}

static VALUE IOBuffer_write_array(VALUE self, VALUE ary, VALUE start_idx, VALUE max_len_v)
{
  if (!RB_TYPE_P(ary, T_ARRAY)) return Qnil;

  puma_iobuf *ib = IOBuffer_unwrap(self);
  long idx = NUM2LONG(start_idx);
  long alen = RARRAY_LEN(ary);
  size_t max_len = NUM2SIZET(max_len_v);

  if (idx < 0 || idx >= alen) {
    return Qtrue;
  }

  const VALUE *ptr = RARRAY_CONST_PTR(ary);
  size_t cur_len = ib->len;
  size_t add_len = 0;
  long end = idx;
  int hit_non_string = 0;

  while (end < alen) {
    VALUE el = ptr[end];
    if (!RB_TYPE_P(el, T_STRING) || CLASS_OF(el) != rb_cString) {
      hit_non_string = 1;
      break;
    }
    size_t slen = (size_t)RSTRING_LEN(el);
    if (slen > SIZE_MAX - add_len || add_len + slen > SIZE_MAX - cur_len) {
      rb_raise(rb_eArgError, "IOBuffer size overflow");
    }
    add_len += slen;
    end++;
    if (slen > 0 && cur_len + add_len > max_len) break;
  }

  if (end == idx) {
    return Qnil;
  }

  if (add_len > 0) {
    iobuf_reserve(ib, add_len);
    ptr = RARRAY_CONST_PTR(ary);
    char *dst = ib->buf + ib->len;
    for (long i = idx; i < end; i++) {
      VALUE el = ptr[i];
      size_t slen = (size_t)RSTRING_LEN(el);
      if (slen > 0) {
        memcpy(dst, RSTRING_PTR(el), slen);
        dst += slen;
      }
    }
    ib->len += add_len;
  }

  RB_GC_GUARD(ary);
  RB_GC_GUARD(self);

  if (!hit_non_string && end == alen && ib->len <= max_len) {
    return Qtrue;
  }
  return LONG2NUM(end);
}

static VALUE IOBuffer_write_chunked(VALUE self, VALUE str)
{
  if (NIL_P(str)) return Qfalse;
  puma_iobuf *ib = IOBuffer_unwrap(self);
  VALUE s = RB_TYPE_P(str, T_STRING) ? str : rb_obj_as_string(str);
  size_t slen = (size_t)RSTRING_LEN(s);
  if (slen == 0) return Qfalse;

  char hex[20];
  char *hp = format_hex_size(hex + sizeof(hex), slen);
  size_t hex_len = (size_t)((hex + sizeof(hex)) - hp);
  size_t overhead = hex_len + 4;
  if (slen > SIZE_MAX - overhead) {
    rb_raise(rb_eArgError, "IOBuffer size overflow");
  }

  size_t total = overhead + slen;
  iobuf_reserve(ib, total);
  char *dst = ib->buf + ib->len;
  memcpy(dst, hp, hex_len);
  dst += hex_len;
  *dst++ = '\r';
  *dst++ = '\n';
  memcpy(dst, RSTRING_PTR(s), slen);
  dst += slen;
  *dst++ = '\r';
  *dst++ = '\n';
  ib->len += total;
  RB_GC_GUARD(s);
  RB_GC_GUARD(self);
  return Qtrue;
}

static VALUE IOBuffer_read_chunked_and_reset(VALUE self, VALUE str)
{
  if (NIL_P(str)) return Qnil;
  puma_iobuf *ib = IOBuffer_unwrap(self);
  VALUE s = RB_TYPE_P(str, T_STRING) ? str : rb_obj_as_string(str);
  size_t slen = (size_t)RSTRING_LEN(s);
  if (slen == 0) return Qnil;

  char hex[20];
  char *hp = format_hex_size(hex + sizeof(hex), slen);
  size_t hex_len = (size_t)((hex + sizeof(hex)) - hp);
  size_t hlen = ib->len;
  size_t overhead = hex_len + 4;
  if (slen > SIZE_MAX - overhead ||
      slen + overhead > SIZE_MAX - hlen ||
      hlen + slen + overhead > (size_t)LONG_MAX) {
    rb_raise(rb_eArgError, "IOBuffer size overflow");
  }

  size_t total = hlen + overhead + slen;
  VALUE out = rb_str_buf_new((long)total);
  char *dst = RSTRING_PTR(out);
  if (hlen > 0) {
    memcpy(dst, ib->buf, hlen);
    dst += hlen;
  }
  memcpy(dst, hp, hex_len);
  dst += hex_len;
  *dst++ = '\r';
  *dst++ = '\n';
  memcpy(dst, RSTRING_PTR(s), slen);
  dst += slen;
  *dst++ = '\r';
  *dst++ = '\n';
  rb_str_set_len(out, (long)total);
  iobuf_reset_internal(ib);
  RB_GC_GUARD(s);
  RB_GC_GUARD(self);
  return out;
}

/*
 * call-seq:
 *   io_buffer.write_response_headers(status, headers, status_codes, is_http11, date_header_enabled, is_1xx) -> Integer or nil
 */
static VALUE IOBuffer_write_response_headers(VALUE self, VALUE status, VALUE headers,
                                             VALUE status_codes, VALUE is_http11,
                                             VALUE date_header_enabled, VALUE is_1xx)
{
  if (!RB_TYPE_P(headers, T_HASH)) {
    return Qnil;
  }

  puma_iobuf *ib = IOBuffer_unwrap(self);
  size_t start_len = ib->len;
  ib->last_content_length = Qnil;
  ib->last_hijack = Qnil;

  long st = NUM2LONG(status);
  int http11 = RTEST(is_http11);

  if (st == 200) {
    if (http11) {
      iobuf_append_bytes(ib, "HTTP/1.1 200 OK\r\n", 17);
    } else {
      iobuf_append_bytes(ib, "HTTP/1.0 200 OK\r\n", 17);
    }
  } else {
    iobuf_append_bytes(ib, http11 ? "HTTP/1.1 " : "HTTP/1.0 ", 9);
    iobuf_append_uint(ib, (long long)st);
    iobuf_append_bytes(ib, " ", 1);
    VALUE reason = RB_TYPE_P(status_codes, T_HASH)
      ? rb_hash_lookup2(status_codes, status, Qundef)
      : Qundef;
    if (reason != Qundef && RB_TYPE_P(reason, T_STRING)) {
      iobuf_append_bytes(ib, RSTRING_PTR(reason), (size_t)RSTRING_LEN(reason));
    } else {
      iobuf_append_bytes(ib, "CUSTOM", 6);
    }
    iobuf_append_bytes(ib, "\r\n", 2);
  }

  struct write_hdr_ctx ctx = { ib, 0, 0 };
  rb_hash_foreach(headers, write_header_foreach_i, (VALUE)&ctx);

  if (ctx.fallback) {
    ib->len = start_len;
    ib->last_content_length = Qnil;
    ib->last_hijack = Qnil;
    return Qnil;
  }

  if (RTEST(date_header_enabled) && !RTEST(is_1xx) && !(ctx.flags & PUMA_RESP_HAS_DATE)) {
    time_t now = time(NULL);
    if (ib->date_sec != now) {
      format_date_header(ib, now);
    }
    if (ib->date_sec == now) {
      iobuf_append_bytes(ib, ib->date_hdr, 37);
    }
  }

  return UINT2NUM(ctx.flags);
}

static VALUE IOBuffer_last_content_length(VALUE self)
{
  puma_iobuf *ib = IOBuffer_unwrap(self);
  return ib->last_content_length;
}

static VALUE IOBuffer_last_hijack(VALUE self)
{
  puma_iobuf *ib = IOBuffer_unwrap(self);
  return ib->last_hijack;
}

/*
 * call-seq:
 *   io_buffer.finish_headers(content_length_or_nil, keep_alive, is_http11, chunked, resp_flags) -> self
 *
 * Exact header order per contract addendum #17:
 *   1. connection: close\r\n (if is_http11 && !keep_alive)
 *      or connection: keep-alive\r\n (if !is_http11 && keep_alive)
 *   2. content-length: <N>\r\n (if content_length_or_nil != nil)
 *      or transfer-encoding: chunked\r\n (if chunked)
 *   3. final \r\n
 */
static VALUE IOBuffer_finish_headers(VALUE self, VALUE content_length, VALUE keep_alive,
                                     VALUE is_http11, VALUE chunked, VALUE resp_flags)
{
  (void)resp_flags;
  puma_iobuf *ib = IOBuffer_unwrap(self);
  int http11 = RTEST(is_http11);
  int ka = RTEST(keep_alive);
  int has_cl = !NIL_P(content_length);
  long long cl_val = has_cl ? NUM2LL(content_length) : 0;

  iobuf_reserve(ib, 80);
  char *p = ib->buf + ib->len;

  if (http11 && !ka) {
    memcpy(p, "connection: close\r\n", 19);
    p += 19;
  } else if (!http11 && ka) {
    memcpy(p, "connection: keep-alive\r\n", 24);
    p += 24;
  }

  if (has_cl) {
    memcpy(p, "content-length: ", 16);
    p += 16;
    char tmp[32];
    char *tp = tmp + sizeof(tmp);
    unsigned long long u;
    int neg = 0;
    if (cl_val < 0) {
      neg = 1;
      u = (unsigned long long)(-(cl_val + 1)) + 1ULL;
    } else {
      u = (unsigned long long)cl_val;
    }
    do {
      *--tp = (char)('0' + (u % 10));
      u /= 10;
    } while (u != 0);
    if (neg) *--tp = '-';
    size_t nlen = (size_t)((tmp + sizeof(tmp)) - tp);
    memcpy(p, tp, nlen);
    p += nlen;
    *p++ = '\r';
    *p++ = '\n';
  } else if (RTEST(chunked)) {
    memcpy(p, "transfer-encoding: chunked\r\n", 28);
    p += 28;
  }

  *p++ = '\r';
  *p++ = '\n';
  ib->len = (size_t)(p - ib->buf);
  return self;
}

#if defined(HAVE_SENDMSG) && defined(HAVE_SYS_UIO_H) && defined(MSG_DONTWAIT)
static inline int is_plain_socket_io(VALUE io)
{
  if (!RB_TYPE_P(io, T_FILE)) return 0;
  VALUE klass = CLASS_OF(io);
  if (cTCPSocket_io == Qundef && rb_const_defined(rb_cObject, id_TCPSocket)) {
    cTCPSocket_io = rb_const_get(rb_cObject, id_TCPSocket);
  }
  if (klass == cTCPSocket_io) return 1;
  if (cUNIXSocket_io == Qundef && rb_const_defined(rb_cObject, id_UNIXSocket)) {
    cUNIXSocket_io = rb_const_get(rb_cObject, id_UNIXSocket);
  }
  if (klass == cUNIXSocket_io) return 1;
  return 0;
}

static inline int get_socket_fd(VALUE io)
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

static inline ssize_t send_response(int fd, const char *headers, size_t hlen,
                                    const char *body, size_t blen)
{
  struct iovec iov[2];
  int iovlen = 0;
  if (hlen > 0) {
    iov[iovlen].iov_base = (void *)headers;
    iov[iovlen].iov_len = hlen;
    iovlen++;
  }
  if (blen > 0) {
    iov[iovlen].iov_base = (void *)body;
    iov[iovlen].iov_len = blen;
    iovlen++;
  }

  struct msghdr msg;
  memset(&msg, 0, sizeof(msg));
  msg.msg_iov = iov;
  msg.msg_iovlen = iovlen;

  int flags = MSG_DONTWAIT;
#ifdef MSG_NOSIGNAL
  flags |= MSG_NOSIGNAL;
#endif
  return sendmsg(fd, &msg, flags);
}

static inline int socket_write_failed(int error)
{
  return error == EPIPE || error == ECONNRESET || error == ETIMEDOUT ||
    error == ENOTCONN || error == EBADF;
}

NORETURN(static void raise_socket_write_error(void));

static void raise_socket_write_error(void)
{
  VALUE error = rb_const_defined_at(mPuma_ref, id_ConnectionError)
    ? rb_const_get_at(mPuma_ref, id_ConnectionError)
    : rb_eIOError;
  rb_raise(error, "Socket timeout writing data");
}

static VALUE flush_response_remaining(puma_iobuf *ib, VALUE socket, VALUE body_str,
                                      VALUE write_timeout, size_t blen, ssize_t n)
{
  int error = n < 0 ? errno : 0;
  if (n < 0 && error != EINTR && error != EAGAIN && error != EWOULDBLOCK) {
    if (socket_write_failed(error)) raise_socket_write_error();
    return Qfalse;
  }

  size_t hlen = ib->len;
  size_t written = n > 0 ? (size_t)n : 0;
  VALUE headers = Qnil;
  /* Keep the unsent headers and original body stable across Ruby waits. */
  if (written < hlen) {
    hlen -= written;
    headers = rb_str_new(ib->buf + written, (long)hlen);
    written = 0;
  } else {
    written -= hlen;
    hlen = 0;
  }
  if (blen > 0) body_str = rb_str_new_frozen(body_str);

  size_t total = hlen + blen;
  while (written < total) {
    if (error == EINTR) {
      rb_thread_check_ints();
    } else if (n <= 0 && !RTEST(rb_funcall(socket, id_wait_writable, 1, write_timeout))) {
      raise_socket_write_error();
    }

    int fd = get_socket_fd(socket);
    if (fd < 0) raise_socket_write_error();

    size_t h_off = written < hlen ? written : hlen;
    size_t b_off = written - h_off;
    const char *hptr = h_off < hlen ? RSTRING_PTR(headers) + h_off : NULL;
    const char *bptr = b_off < blen ? RSTRING_PTR(body_str) + b_off : NULL;
    n = send_response(fd, hptr, hlen - h_off, bptr, blen - b_off);
    error = n < 0 ? errno : 0;
    if (n > 0) {
      written += (size_t)n;
    } else if (n < 0 && error != EINTR && error != EAGAIN && error != EWOULDBLOCK) {
      raise_socket_write_error();
    }
  }

  iobuf_reset_internal(ib);
  RB_GC_GUARD(headers);
  RB_GC_GUARD(body_str);
  return Qtrue;
}
#endif

/*
 * call-seq:
 *   io_buffer.flush_to_socket(socket, body_str_or_nil = nil) -> true | :partial | false
 *   io_buffer.flush_to_socket(socket, body_str_or_nil, write_timeout) -> true | false
 */
static VALUE IOBuffer_flush_to_socket(int argc, VALUE *argv, VALUE self)
{
#if defined(HAVE_SENDMSG) && defined(HAVE_SYS_UIO_H) && defined(MSG_DONTWAIT)
  int use_cursor = argc == 3;
  VALUE socket, body_str;
  if (use_cursor) {
    socket = argv[0];
    body_str = argv[1];
  } else {
    rb_scan_args(argc, argv, "11", &socket, &body_str);
  }

  if (!is_plain_socket_io(socket)) {
    return Qfalse;
  }

  if (!NIL_P(body_str) && !RB_TYPE_P(body_str, T_STRING)) {
    return Qfalse;
  }

  int fd = get_socket_fd(socket);
  if (fd < 0) {
    return Qfalse;
  }

  puma_iobuf *ib = IOBuffer_unwrap(self);
  size_t hlen = ib->len;
  size_t blen = NIL_P(body_str) ? 0 : (size_t)RSTRING_LEN(body_str);
  size_t total = hlen + blen;
  if (total == 0) {
    iobuf_reset_internal(ib);
    return Qtrue;
  }

  const char *bptr = blen > 0 ? RSTRING_PTR(body_str) : NULL;
  ssize_t n;
  do {
    n = send_response(fd, ib->buf, hlen, bptr, blen);
  } while (!use_cursor && n < 0 && errno == EINTR);

  if (n >= 0 && (size_t)n == total) {
    RB_GC_GUARD(body_str);
    iobuf_reset_internal(ib);
    return Qtrue;
  }

  if (use_cursor) {
    VALUE result = flush_response_remaining(ib, socket, body_str, argv[2], blen, n);
    RB_GC_GUARD(self);
    return result;
  }

  if (n < 0) {
    int e = errno;
    if (e == EAGAIN || e == EWOULDBLOCK) {
      if (blen > 0) {
        iobuf_append_bytes(ib, bptr, blen);
      }
      RB_GC_GUARD(body_str);
      return sym_partial;
    }
    if (socket_write_failed(e)) raise_socket_write_error();
    RB_GC_GUARD(body_str);
    return Qfalse;
  }

  /* Partial write: compact remaining unwritten bytes into ib->buf */
  size_t written = (size_t)n;
  if (written < hlen) {
    size_t h_rem = hlen - written;
    memmove(ib->buf, ib->buf + written, h_rem);
    ib->len = h_rem;
    if (blen > 0) {
      iobuf_append_bytes(ib, bptr, blen);
    }
  } else {
    size_t b_off = written - hlen;
    size_t b_rem = blen - b_off;
    ib->len = 0;
    if (b_rem > 0) {
      iobuf_append_bytes(ib, bptr + b_off, b_rem);
    }
  }
  RB_GC_GUARD(body_str);
  return sym_partial;
#else
  (void)argc; (void)argv; (void)self;
  return Qfalse;
#endif
}

void Init_response_io(VALUE mPuma)
{
  id_to_i = rb_intern("to_i");
#if defined(HAVE_SENDMSG) && defined(HAVE_SYS_UIO_H) && defined(MSG_DONTWAIT)
  mPuma_ref = mPuma;
  rb_global_variable(&mPuma_ref);
  rb_global_variable(&cTCPSocket_io);
  rb_global_variable(&cUNIXSocket_io);
  sym_partial = ID2SYM(rb_intern("partial"));
  id_TCPSocket = rb_intern("TCPSocket");
  id_UNIXSocket = rb_intern("UNIXSocket");
  id_ConnectionError = rb_intern("ConnectionError");
  id_wait_writable = rb_intern("wait_writable");
#endif

  init_response_tables();

  VALUE cIOBuffer = rb_define_class_under(mPuma, "IOBuffer", rb_cObject);

  rb_define_const(cIOBuffer, "RESP_HAS_CL",     UINT2NUM(PUMA_RESP_HAS_CL));
  rb_define_const(cIOBuffer, "RESP_HAS_TE",     UINT2NUM(PUMA_RESP_HAS_TE));
  rb_define_const(cIOBuffer, "RESP_HAS_CONN",   UINT2NUM(PUMA_RESP_HAS_CONN));
  rb_define_const(cIOBuffer, "RESP_HAS_HIJACK", UINT2NUM(PUMA_RESP_HAS_HIJACK));
  rb_define_const(cIOBuffer, "RESP_HAS_DATE",   UINT2NUM(PUMA_RESP_HAS_DATE));

  rb_define_alloc_func(cIOBuffer, IOBuffer_alloc);
  rb_define_method(cIOBuffer, "initialize", IOBuffer_init, 0);
  rb_define_method(cIOBuffer, "<<", IOBuffer_lshift, 1);
  rb_define_method(cIOBuffer, "write", IOBuffer_write, -1);
  rb_define_method(cIOBuffer, "append", IOBuffer_write, -1);
  rb_define_method(cIOBuffer, "size", IOBuffer_size_m, 0);
  rb_define_method(cIOBuffer, "length", IOBuffer_size_m, 0);
  rb_define_method(cIOBuffer, "empty?", IOBuffer_empty_p, 0);
  rb_define_method(cIOBuffer, "reset", IOBuffer_reset, 0);
  rb_define_method(cIOBuffer, "clear", IOBuffer_reset, 0);
  rb_define_method(cIOBuffer, "to_s", IOBuffer_to_s, 0);
  rb_define_method(cIOBuffer, "read_and_reset", IOBuffer_read_and_reset, 0);
  rb_define_method(cIOBuffer, "read_and_reset_with", IOBuffer_read_and_reset_with, 1);
  rb_define_method(cIOBuffer, "array_body_bytesize", IOBuffer_array_body_bytesize, 1);
  rb_define_method(cIOBuffer, "write_array", IOBuffer_write_array, 3);
  rb_define_method(cIOBuffer, "write_chunked", IOBuffer_write_chunked, 1);
  rb_define_method(cIOBuffer, "read_chunked_and_reset", IOBuffer_read_chunked_and_reset, 1);

  rb_define_method(cIOBuffer, "write_response_headers", IOBuffer_write_response_headers, 6);
  rb_define_method(cIOBuffer, "last_content_length", IOBuffer_last_content_length, 0);
  rb_define_method(cIOBuffer, "last_hijack", IOBuffer_last_hijack, 0);
  rb_define_method(cIOBuffer, "finish_headers", IOBuffer_finish_headers, 5);
  rb_define_method(cIOBuffer, "flush_to_socket", IOBuffer_flush_to_socket, -1);
}
