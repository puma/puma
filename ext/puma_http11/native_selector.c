/**
 * Native ONESHOT kqueue (macOS/BSD) / epoll (Linux) selector for Puma::Reactor.
 *
 * Allows worker threads to arm fds directly via EV_ONESHOT / EPOLLONESHOT
 * without wakeup-pipe writes, deregister syscalls, or per-registration monitor
 * allocations. Only defined when kqueue or epoll_create1 is available.
 */

#include "ruby.h"
#include "ruby/io.h"
#include "ruby/thread.h"
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>

#if defined(HAVE_KQUEUE)
#include <sys/types.h>
#include <sys/event.h>
#include <sys/time.h>
#define PUMA_USE_KQUEUE 1
#elif defined(HAVE_EPOLL_CREATE1) && defined(HAVE_EVENTFD)
#include <sys/epoll.h>
#include <sys/eventfd.h>
#define PUMA_USE_EPOLL 1
#endif

#if defined(PUMA_USE_KQUEUE) || defined(PUMA_USE_EPOLL)

#define NS_INIT_CAP    256
#define NS_MAX_EVENTS  128
#define NS_FILTER_READ  1
#define NS_FILTER_WRITE 2
#define NS_EPOLL_ADDED  4

typedef struct {
  int fd;          /* kqueue fd or epoll fd (-1 when closed) */
#ifdef PUMA_USE_EPOLL
  int evfd;        /* eventfd for wakeup (-1 when closed) */
#endif
  VALUE *clients;  /* indexed by fd; Qnil when slot is unarmed */
  uint8_t *filters;/* bit 0=read, bit 1=write, bit 2=epoll_added */
  size_t cap;
  size_t max_fd;   /* upper bound + 1 of ever-armed fds for fast mark/drain */
} puma_native_selector;

static VALUE sym_duplicate;

static inline void ns_ensure_cap(puma_native_selector *ns, int fd)
{
  if ((size_t)fd < ns->cap) return;

  size_t old_cap = ns->cap;
  size_t new_cap = old_cap ? old_cap : NS_INIT_CAP;
  while (new_cap <= (size_t)fd) {
    new_cap <<= 1;
  }

  ns->clients = (VALUE *)xrealloc(ns->clients, new_cap * sizeof(VALUE));
  ns->filters = (uint8_t *)xrealloc(ns->filters, new_cap * sizeof(uint8_t));

  for (size_t i = old_cap; i < new_cap; i++) {
    ns->clients[i] = Qnil;
    ns->filters[i] = 0;
  }
  ns->cap = new_cap;
}

static void ns_wakeup_raw(puma_native_selector *ns)
{
  if (ns->fd < 0) return;
#ifdef PUMA_USE_KQUEUE
  struct kevent ev;
  EV_SET(&ev, 1, EVFILT_USER, 0, NOTE_TRIGGER, 0, NULL);
  int rc;
  do {
    rc = kevent(ns->fd, &ev, 1, NULL, 0, NULL);
  } while (rc < 0 && errno == EINTR);
#elif defined(PUMA_USE_EPOLL)
  if (ns->evfd < 0) return;
  uint64_t one = 1;
  ssize_t rc;
  do {
    rc = write(ns->evfd, &one, sizeof(one));
  } while (rc < 0 && errno == EINTR);
  (void)rc;
#endif
}

static void ns_ubf(void *arg)
{
  puma_native_selector *ns = (puma_native_selector *)arg;
  ns_wakeup_raw(ns);
}

static void ns_disarm_fd_kernel(puma_native_selector *ns, int fd, uint8_t filter_bits)
{
  if (ns->fd < 0 || fd < 0) return;
#ifdef PUMA_USE_KQUEUE
  struct kevent ev;
  if (filter_bits & NS_FILTER_READ) {
    EV_SET(&ev, (uintptr_t)fd, EVFILT_READ, EV_DELETE, 0, 0, NULL);
    kevent(ns->fd, &ev, 1, NULL, 0, NULL);
  }
  if (filter_bits & NS_FILTER_WRITE) {
    EV_SET(&ev, (uintptr_t)fd, EVFILT_WRITE, EV_DELETE, 0, 0, NULL);
    kevent(ns->fd, &ev, 1, NULL, 0, NULL);
  }
#elif defined(PUMA_USE_EPOLL)
  if (filter_bits & NS_EPOLL_ADDED) {
    epoll_ctl(ns->fd, EPOLL_CTL_DEL, fd, NULL);
  }
#endif
}

static void ns_close_fds(puma_native_selector *ns)
{
  if (ns->fd >= 0) {
    close(ns->fd);
    ns->fd = -1;
  }
#ifdef PUMA_USE_EPOLL
  if (ns->evfd >= 0) {
    close(ns->evfd);
    ns->evfd = -1;
  }
#endif
}

static void ns_mark(void *ptr)
{
  puma_native_selector *ns = (puma_native_selector *)ptr;
  for (size_t i = 0; i < ns->max_fd; i++) {
    if (!NIL_P(ns->clients[i])) {
      rb_gc_mark_movable(ns->clients[i]);
    }
  }
}

static void ns_compact(void *ptr)
{
  puma_native_selector *ns = (puma_native_selector *)ptr;
  for (size_t i = 0; i < ns->max_fd; i++) {
    if (!NIL_P(ns->clients[i])) {
      ns->clients[i] = rb_gc_location(ns->clients[i]);
    }
  }
}

static void ns_free(void *ptr)
{
  puma_native_selector *ns = (puma_native_selector *)ptr;
  ns_close_fds(ns);
  if (ns->clients) {
    xfree(ns->clients);
    ns->clients = NULL;
  }
  if (ns->filters) {
    xfree(ns->filters);
    ns->filters = NULL;
  }
  xfree(ns);
}

static size_t ns_memsize(const void *ptr)
{
  const puma_native_selector *ns = (const puma_native_selector *)ptr;
  return sizeof(puma_native_selector) + ns->cap * (sizeof(VALUE) + sizeof(uint8_t));
}

static const rb_data_type_t NativeSelector_data_type = {
  .wrap_struct_name = "Puma::NativeSelector",
  .function = {
    .dmark = ns_mark,
    .dfree = ns_free,
    .dsize = ns_memsize,
    .dcompact = ns_compact,
  },
  .flags = RUBY_TYPED_FREE_IMMEDIATELY,
};

static inline puma_native_selector *ns_unwrap(VALUE self)
{
  puma_native_selector *ns;
  TypedData_Get_Struct(self, puma_native_selector, &NativeSelector_data_type, ns);
  return ns;
}

static VALUE ns_alloc(VALUE klass)
{
  puma_native_selector *ns = ALLOC_N(puma_native_selector, 1);
  memset(ns, 0, sizeof(puma_native_selector));
  ns->fd = -1;
#ifdef PUMA_USE_EPOLL
  ns->evfd = -1;
#endif
  return TypedData_Wrap_Struct(klass, &NativeSelector_data_type, ns);
}

static VALUE ns_init(VALUE self)
{
  puma_native_selector *ns = ns_unwrap(self);
#ifdef PUMA_USE_KQUEUE
  int kq = kqueue();
  if (kq < 0) {
    rb_sys_fail("kqueue");
  }
  fcntl(kq, F_SETFD, FD_CLOEXEC);

  struct kevent ev;
  EV_SET(&ev, 1, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, NULL);
  if (kevent(kq, &ev, 1, NULL, 0, NULL) < 0) {
    int err = errno;
    close(kq);
    errno = err;
    rb_sys_fail("kevent(EVFILT_USER)");
  }
  ns->fd = kq;
#elif defined(PUMA_USE_EPOLL)
  int epfd = epoll_create1(EPOLL_CLOEXEC);
  if (epfd < 0) {
    rb_sys_fail("epoll_create1");
  }
  int evfd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
  if (evfd < 0) {
    int err = errno;
    close(epfd);
    errno = err;
    rb_sys_fail("eventfd");
  }
  struct epoll_event ev;
  ev.events = EPOLLIN;
  ev.data.fd = evfd;
  if (epoll_ctl(epfd, EPOLL_CTL_ADD, evfd, &ev) < 0) {
    int err = errno;
    close(evfd);
    close(epfd);
    errno = err;
    rb_sys_fail("epoll_ctl(eventfd)");
  }
  ns->fd = epfd;
  ns->evfd = evfd;
#endif
  return self;
}

#if !(defined(HAVE_RB_IO_CLOSED_P) && defined(HAVE_RB_IO_DESCRIPTOR))
static VALUE safe_io_descriptor_body(VALUE io)
{
#ifdef HAVE_RB_IO_DESCRIPTOR
  return INT2NUM(rb_io_descriptor(io));
#else
  rb_io_t *fptr;
  GetOpenFile(io, fptr);
  return INT2NUM(fptr->fd);
#endif
}

/* Safe fd extraction returning -1 for non-IO or closed IO without raising */
static inline int safe_get_fd(VALUE io)
{
  if (!RB_TYPE_P(io, T_FILE)) return -1;
  int state = 0;
  VALUE res = rb_protect(safe_io_descriptor_body, io, &state);
  if (state != 0) {
    rb_set_errinfo(Qnil);
    return -1;
  }
  return NUM2INT(res);
}
#endif

/* Fast fd extraction without setjmp when rb_io_closed_p + rb_io_descriptor exist */
static inline int fast_get_fd(VALUE io)
{
  if (!RB_TYPE_P(io, T_FILE)) return -1;
#if defined(HAVE_RB_IO_CLOSED_P) && defined(HAVE_RB_IO_DESCRIPTOR)
  if (RTEST(rb_io_closed_p(io))) return -1;
  return rb_io_descriptor(io);
#else
  return safe_get_fd(io);
#endif
}

/*
 * call-seq:
 *   selector.arm(client, io, write_interest = false) -> true | :duplicate | false
 */
static VALUE ns_arm(int argc, VALUE *argv, VALUE self)
{
  VALUE client, io, write_interest;
  rb_scan_args(argc, argv, "21", &client, &io, &write_interest);

  puma_native_selector *ns = ns_unwrap(self);
  if (ns->fd < 0) return Qfalse;

  int fd = fast_get_fd(io);
  if (fd < 0) return Qfalse;

  ns_ensure_cap(ns, fd);

  if (!NIL_P(ns->clients[fd])) {
    return sym_duplicate;
  }

  int want_write = RTEST(write_interest);

#ifdef PUMA_USE_KQUEUE
  int16_t filter = want_write ? EVFILT_WRITE : EVFILT_READ;
  struct kevent ev;
  EV_SET(&ev, (uintptr_t)fd, filter, EV_ADD | EV_ENABLE | EV_ONESHOT, 0, 0, NULL);
  int rc;
  do {
    rc = kevent(ns->fd, &ev, 1, NULL, 0, NULL);
  } while (rc < 0 && errno == EINTR);
  if (rc < 0) {
    return Qfalse;
  }
  ns->clients[fd] = client;
  ns->filters[fd] = (uint8_t)(want_write ? NS_FILTER_WRITE : NS_FILTER_READ);
#elif defined(PUMA_USE_EPOLL)
  struct epoll_event ev;
  ev.events = (uint32_t)(want_write ? EPOLLOUT : EPOLLIN) | EPOLLONESHOT;
  ev.data.fd = fd;
  int op = (ns->filters[fd] & NS_EPOLL_ADDED) ? EPOLL_CTL_MOD : EPOLL_CTL_ADD;
  int rc = epoll_ctl(ns->fd, op, fd, &ev);
  if (rc < 0 && errno == ENOENT && op == EPOLL_CTL_MOD) {
    rc = epoll_ctl(ns->fd, EPOLL_CTL_ADD, fd, &ev);
  } else if (rc < 0 && errno == EEXIST && op == EPOLL_CTL_ADD) {
    rc = epoll_ctl(ns->fd, EPOLL_CTL_MOD, fd, &ev);
  }
  if (rc < 0) {
    return Qfalse;
  }
  ns->clients[fd] = client;
  ns->filters[fd] = (uint8_t)((want_write ? NS_FILTER_WRITE : NS_FILTER_READ) | NS_EPOLL_ADDED);
#endif

  if ((size_t)fd + 1 > ns->max_fd) {
    ns->max_fd = (size_t)fd + 1;
  }
  return Qtrue;
}

/*
 * call-seq:
 *   selector.disarm(io) -> true | false
 */
static VALUE ns_disarm(VALUE self, VALUE io)
{
  puma_native_selector *ns = ns_unwrap(self);
  if (ns->fd < 0) return Qfalse;

  int fd = fast_get_fd(io);
  if (fd < 0 || (size_t)fd >= ns->cap) return Qfalse;

  uint8_t fbits = ns->filters[fd];
  int was_armed = !NIL_P(ns->clients[fd]);

  ns_disarm_fd_kernel(ns, fd, fbits);
  ns->clients[fd] = Qnil;
  ns->filters[fd] = 0;

  return was_armed ? Qtrue : Qfalse;
}

struct wait_args {
  int kfd;
  int nev;
  int err;
#ifdef PUMA_USE_KQUEUE
  struct kevent events[NS_MAX_EVENTS];
  struct timespec ts;
  struct timespec *ts_ptr;
#elif defined(PUMA_USE_EPOLL)
  struct epoll_event events[NS_MAX_EVENTS];
  int timeout_ms;
#endif
};

static void *ns_wait_nogvl(void *arg)
{
  struct wait_args *wa = (struct wait_args *)arg;
#ifdef PUMA_USE_KQUEUE
  wa->nev = kevent(wa->kfd, NULL, 0, wa->events, NS_MAX_EVENTS, wa->ts_ptr);
#elif defined(PUMA_USE_EPOLL)
  wa->nev = epoll_wait(wa->kfd, wa->events, NS_MAX_EVENTS, wa->timeout_ms);
#endif
  wa->err = (wa->nev < 0) ? errno : 0;
  return NULL;
}

/*
 * call-seq:
 *   selector.select_ready(timeout_sec_or_nil, out_array) -> Integer
 */
static VALUE ns_select_ready(VALUE self, VALUE timeout_val, VALUE out_array)
{
  puma_native_selector *ns = ns_unwrap(self);
  Check_Type(out_array, T_ARRAY);

  if (ns->fd < 0) {
    return INT2FIX(0);
  }

  struct wait_args wa;
  wa.kfd = ns->fd;
  wa.nev = 0;
  wa.err = 0;

#ifdef PUMA_USE_KQUEUE
  if (NIL_P(timeout_val)) {
    wa.ts_ptr = NULL;
  } else {
    double sec = NUM2DBL(timeout_val);
    if (sec <= 0.0) {
      wa.ts.tv_sec = 0;
      wa.ts.tv_nsec = 0;
    } else {
      wa.ts.tv_sec = (time_t)sec;
      long nsec = (long)((sec - (double)wa.ts.tv_sec) * 1e9);
      if (nsec < 0) nsec = 0;
      if (nsec > 999999999L) nsec = 999999999L;
      wa.ts.tv_nsec = nsec;
    }
    wa.ts_ptr = &wa.ts;
  }
#elif defined(PUMA_USE_EPOLL)
  if (NIL_P(timeout_val)) {
    wa.timeout_ms = -1;
  } else {
    double sec = NUM2DBL(timeout_val);
    if (sec <= 0.0) {
      wa.timeout_ms = 0;
    } else {
      long ms = (long)(sec * 1000.0 + 0.5);
      if (ms <= 0) ms = 1;
      if (ms > INT32_MAX) ms = INT32_MAX;
      wa.timeout_ms = (int)ms;
    }
  }
#endif

  rb_thread_call_without_gvl(ns_wait_nogvl, &wa, ns_ubf, ns);

  if (wa.nev <= 0) {
    if (wa.nev < 0 && wa.err != EINTR && wa.err != EBADF) {
      errno = wa.err;
      rb_sys_fail("NativeSelector#select_ready");
    }
    return INT2FIX(0);
  }

  int count = 0;
  for (int i = 0; i < wa.nev; i++) {
#ifdef PUMA_USE_KQUEUE
    if (wa.events[i].filter == EVFILT_USER) {
      continue;
    }
    int fd = (int)wa.events[i].ident;
    if (fd >= 0 && (size_t)fd < ns->cap) {
      VALUE client = ns->clients[fd];
      if (!NIL_P(client)) {
        ns->clients[fd] = Qnil;
        ns->filters[fd] = 0;
        rb_ary_push(out_array, client);
        count++;
      }
    }
#elif defined(PUMA_USE_EPOLL)
    int fd = wa.events[i].data.fd;
    if (fd == ns->evfd) {
      uint64_t val;
      ssize_t r;
      do {
        r = read(ns->evfd, &val, sizeof(val));
      } while (r < 0 && errno == EINTR);
      (void)r;
      continue;
    }
    if (fd >= 0 && (size_t)fd < ns->cap) {
      VALUE client = ns->clients[fd];
      if (!NIL_P(client)) {
        ns->clients[fd] = Qnil;
        /* Keep NS_EPOLL_ADDED bit since EPOLLONESHOT leaves fd in epoll set */
        ns->filters[fd] &= NS_EPOLL_ADDED;
        rb_ary_push(out_array, client);
        count++;
      }
    }
#endif
  }

  return INT2FIX(count);
}

static VALUE ns_wakeup(VALUE self)
{
  puma_native_selector *ns = ns_unwrap(self);
  ns_wakeup_raw(ns);
  return Qnil;
}

static VALUE ns_drain_all(VALUE self)
{
  puma_native_selector *ns = ns_unwrap(self);
  VALUE ary = rb_ary_new();

  for (size_t fd = 0; fd < ns->max_fd; fd++) {
    VALUE client = ns->clients[fd];
    if (!NIL_P(client)) {
      rb_ary_push(ary, client);
      ns_disarm_fd_kernel(ns, (int)fd, ns->filters[fd]);
      ns->clients[fd] = Qnil;
      ns->filters[fd] = 0;
    }
  }
  ns->max_fd = 0;
  return ary;
}

static VALUE ns_close(VALUE self)
{
  puma_native_selector *ns = ns_unwrap(self);
  ns_close_fds(ns);
  for (size_t i = 0; i < ns->max_fd; i++) {
    ns->clients[i] = Qnil;
    ns->filters[i] = 0;
  }
  ns->max_fd = 0;
  return Qnil;
}

void Init_native_selector(VALUE mPuma)
{
  sym_duplicate = ID2SYM(rb_intern("duplicate"));

  VALUE cNativeSelector = rb_define_class_under(mPuma, "NativeSelector", rb_cObject);
  rb_define_alloc_func(cNativeSelector, ns_alloc);
  rb_define_method(cNativeSelector, "initialize", ns_init, 0);
  rb_define_method(cNativeSelector, "arm", ns_arm, -1);
  rb_define_method(cNativeSelector, "disarm", ns_disarm, 1);
  rb_define_method(cNativeSelector, "select_ready", ns_select_ready, 2);
  rb_define_method(cNativeSelector, "wakeup", ns_wakeup, 0);
  rb_define_method(cNativeSelector, "drain_all", ns_drain_all, 0);
  rb_define_method(cNativeSelector, "close", ns_close, 0);
}

#else

void Init_native_selector(VALUE mPuma)
{
  (void)mPuma;
}

#endif
