/**
 * Native kqueue (macOS/BSD) / epoll (Linux) selector for Puma::Reactor.
 *
 * On macOS/BSD, uses batched EV_ONESHOT kqueue changelists.
 * On Linux, uses spurious-event-only lazy-disarm level-triggered epoll with
 * last_io fd-reuse detection, 32-bit generation tags, and coalesced eventfd
 * wakeups so steady-state keep-alive re-arms require zero epoll_ctl syscalls.
 * Only defined when kqueue or epoll_create1 is available.
 */

#include "ruby.h"
#include "ruby/io.h"
#include "ruby/thread.h"
#include <errno.h>
#include <stdint.h>
#include <string.h>

#ifdef HAVE_KQUEUE
#include <sys/types.h>
#include <sys/event.h>
#endif

#if defined(HAVE_KQUEUE) && defined(EVFILT_USER) && defined(NOTE_TRIGGER)
#include <fcntl.h>
#include <pthread.h>
#include <sys/time.h>
#include <unistd.h>
#define PUMA_USE_KQUEUE 1
#elif defined(HAVE_EPOLL_CREATE1) && defined(HAVE_EVENTFD)
#include <fcntl.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <time.h>
#include <unistd.h>
#define PUMA_USE_EPOLL 1
#endif

#if defined(PUMA_USE_KQUEUE) || defined(PUMA_USE_EPOLL)

#define NS_INIT_CAP    256
#define NS_MAX_EVENTS  128
#define NS_FILTER_READ  1
#define NS_FILTER_WRITE 2
#ifdef PUMA_USE_KQUEUE
#define NS_PENDING      8
#endif

typedef struct {
  int fd;          /* kqueue fd or epoll fd (-1 when closed) */
#ifdef PUMA_USE_KQUEUE
  pthread_mutex_t lock;
  int lock_init;
  int in_kevent;
  struct kevent *pending_changes;
  size_t pending_count;
  size_t pending_cap;
  struct kevent *submit_changes;
  size_t submit_cap;
  uintptr_t *gens; /* per-fd generation tag matching kevent.udata */
  uintptr_t next_gen;
#elif defined(PUMA_USE_EPOLL)
  int evfd;              /* eventfd for wakeup (-1 when closed) */
  int wakeup_pending;    /* atomic coalescing flag for eventfd */
  VALUE *last_io;        /* last IO object registered in kernel epfd for fd */
  uint8_t *kernel_events;/* 0, NS_FILTER_READ, or NS_FILTER_WRITE in kernel epfd */
  uint32_t *gens;        /* per-fd 32-bit generation tag packed in ev.data.u64 */
  uint32_t next_gen;
#endif
  VALUE *clients;  /* indexed by fd; Qnil when slot is unarmed */
  uint8_t *filters;/* bit 0=read, bit 1=write, (kqueue: bit 3=pending) */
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
#ifdef PUMA_USE_KQUEUE
  ns->gens = (uintptr_t *)xrealloc(ns->gens, new_cap * sizeof(uintptr_t));
#elif defined(PUMA_USE_EPOLL)
  ns->last_io = (VALUE *)xrealloc(ns->last_io, new_cap * sizeof(VALUE));
  ns->kernel_events = (uint8_t *)xrealloc(ns->kernel_events, new_cap * sizeof(uint8_t));
  ns->gens = (uint32_t *)xrealloc(ns->gens, new_cap * sizeof(uint32_t));
#endif

  for (size_t i = old_cap; i < new_cap; i++) {
    ns->clients[i] = Qnil;
    ns->filters[i] = 0;
#ifdef PUMA_USE_KQUEUE
    ns->gens[i] = 0;
#elif defined(PUMA_USE_EPOLL)
    ns->last_io[i] = Qnil;
    ns->kernel_events[i] = 0;
    ns->gens[i] = 0;
#endif
  }
  ns->cap = new_cap;
}

#ifdef PUMA_USE_KQUEUE
/* Must be called with GVL held and WITHOUT holding ns->lock (xrealloc may GC). */
static inline void ns_ensure_pending_cap(puma_native_selector *ns)
{
  if (ns->pending_count < ns->pending_cap) return;

  size_t new_cap = ns->pending_cap ? (ns->pending_cap << 1) : NS_INIT_CAP;
  ns->pending_changes = (struct kevent *)xrealloc(
    ns->pending_changes, new_cap * sizeof(struct kevent)
  );
  ns->pending_cap = new_cap;
}
#endif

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

#ifdef PUMA_USE_KQUEUE
static void ns_disarm_fd_kernel(puma_native_selector *ns, int fd, uint8_t filter_bits)
{
  if (ns->fd < 0 || fd < 0) return;
  struct kevent ev;
  if (filter_bits & NS_FILTER_READ) {
    EV_SET(&ev, (uintptr_t)fd, EVFILT_READ, EV_DELETE, 0, 0, NULL);
    kevent(ns->fd, &ev, 1, NULL, 0, NULL);
  }
  if (filter_bits & NS_FILTER_WRITE) {
    EV_SET(&ev, (uintptr_t)fd, EVFILT_WRITE, EV_DELETE, 0, 0, NULL);
    kevent(ns->fd, &ev, 1, NULL, 0, NULL);
  }
}
#endif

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
  __atomic_store_n(&ns->wakeup_pending, 0, __ATOMIC_SEQ_CST);
#endif
}

static void ns_mark(void *ptr)
{
  puma_native_selector *ns = (puma_native_selector *)ptr;
  for (size_t i = 0; i < ns->max_fd; i++) {
    if (!NIL_P(ns->clients[i])) {
      rb_gc_mark_movable(ns->clients[i]);
    }
#ifdef PUMA_USE_EPOLL
    if (!NIL_P(ns->last_io[i])) {
      rb_gc_mark_movable(ns->last_io[i]);
    }
#endif
  }
}

static void ns_compact(void *ptr)
{
  puma_native_selector *ns = (puma_native_selector *)ptr;
  for (size_t i = 0; i < ns->max_fd; i++) {
    if (!NIL_P(ns->clients[i])) {
      ns->clients[i] = rb_gc_location(ns->clients[i]);
    }
#ifdef PUMA_USE_EPOLL
    if (!NIL_P(ns->last_io[i])) {
      ns->last_io[i] = rb_gc_location(ns->last_io[i]);
    }
#endif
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
#ifdef PUMA_USE_KQUEUE
  if (ns->gens) {
    xfree(ns->gens);
    ns->gens = NULL;
  }
  if (ns->pending_changes) {
    xfree(ns->pending_changes);
    ns->pending_changes = NULL;
  }
  if (ns->submit_changes) {
    xfree(ns->submit_changes);
    ns->submit_changes = NULL;
  }
  if (ns->lock_init) {
    pthread_mutex_destroy(&ns->lock);
    ns->lock_init = 0;
  }
#elif defined(PUMA_USE_EPOLL)
  if (ns->last_io) {
    xfree(ns->last_io);
    ns->last_io = NULL;
  }
  if (ns->kernel_events) {
    xfree(ns->kernel_events);
    ns->kernel_events = NULL;
  }
  if (ns->gens) {
    xfree(ns->gens);
    ns->gens = NULL;
  }
#endif
  xfree(ns);
}

static size_t ns_memsize(const void *ptr)
{
  const puma_native_selector *ns = (const puma_native_selector *)ptr;
  size_t sz = sizeof(puma_native_selector) + ns->cap * (sizeof(VALUE) + sizeof(uint8_t));
#ifdef PUMA_USE_KQUEUE
  sz += ns->cap * sizeof(uintptr_t);
  sz += (ns->pending_cap + ns->submit_cap) * sizeof(struct kevent);
#elif defined(PUMA_USE_EPOLL)
  sz += ns->cap * (sizeof(VALUE) + sizeof(uint8_t) + sizeof(uint32_t));
#endif
  return sz;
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
#ifdef PUMA_USE_KQUEUE
  if (pthread_mutex_init(&ns->lock, NULL) == 0) {
    ns->lock_init = 1;
  }
  ns->next_gen = 1;
#elif defined(PUMA_USE_EPOLL)
  ns->evfd = -1;
  ns->next_gen = 1;
#endif
  return TypedData_Wrap_Struct(klass, &NativeSelector_data_type, ns);
}

static VALUE ns_init(VALUE self)
{
  puma_native_selector *ns = ns_unwrap(self);
  if (ns->fd >= 0) {
    ns_close_fds(ns);
    for (size_t i = 0; i < ns->max_fd; i++) {
      ns->clients[i] = Qnil;
      ns->filters[i] = 0;
#ifdef PUMA_USE_KQUEUE
      ns->gens[i]++;
#elif defined(PUMA_USE_EPOLL)
      ns->last_io[i] = Qnil;
      ns->kernel_events[i] = 0;
      ns->gens[i]++;
      if (ns->gens[i] == 0) ns->gens[i]++;
#endif
    }
    ns->max_fd = 0;
#ifdef PUMA_USE_KQUEUE
    pthread_mutex_lock(&ns->lock);
    ns->pending_count = 0;
    pthread_mutex_unlock(&ns->lock);
#endif
  }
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
  ev.data.u64 = (uint64_t)(uint32_t)evfd; /* gen == 0 sentinel for eventfd */
  if (epoll_ctl(epfd, EPOLL_CTL_ADD, evfd, &ev) < 0) {
    int err = errno;
    close(evfd);
    close(epfd);
    errno = err;
    rb_sys_fail("epoll_ctl(eventfd)");
  }
  ns->fd = epfd;
  ns->evfd = evfd;
  __atomic_store_n(&ns->wakeup_pending, 0, __ATOMIC_SEQ_CST);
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
  uintptr_t gen = ++ns->next_gen;
  if (gen == 0) gen = ++ns->next_gen;

  struct kevent ev;
  EV_SET(&ev, (uintptr_t)fd, filter, EV_ADD | EV_ENABLE | EV_ONESHOT, 0, 0, (void *)gen);

  /* Grow pending_changes before locking ns->lock (xrealloc may GC/longjmp) */
  ns_ensure_pending_cap(ns);

  int queued = 0;
  pthread_mutex_lock(&ns->lock);
  if (!ns->in_kevent && ns->pending_count < ns->pending_cap) {
    ns->pending_changes[ns->pending_count++] = ev;
    queued = 1;
  }
  pthread_mutex_unlock(&ns->lock);

  if (queued) {
    ns->clients[fd] = client;
    ns->filters[fd] = (uint8_t)((want_write ? NS_FILTER_WRITE : NS_FILTER_READ) | NS_PENDING);
    ns->gens[fd] = gen;
  } else {
    int rc;
    do {
      rc = kevent(ns->fd, &ev, 1, NULL, 0, NULL);
    } while (rc < 0 && errno == EINTR);
    if (rc < 0) {
      return Qfalse;
    }
    ns->clients[fd] = client;
    ns->filters[fd] = (uint8_t)(want_write ? NS_FILTER_WRITE : NS_FILTER_READ);
    ns->gens[fd] = gen;
  }
#elif defined(PUMA_USE_EPOLL)
  uint8_t want_bits = (uint8_t)(want_write ? NS_FILTER_WRITE : NS_FILTER_READ);
  if (ns->kernel_events[fd] == want_bits && ns->last_io[fd] == io) {
    /* Zero-syscall keep-alive fast path: fd is already registered in kernel epfd
     * with the exact same interest and same Ruby IO object. */
    ns->clients[fd] = client;
    ns->filters[fd] = want_bits;
  } else {
    uint32_t gen = ++ns->next_gen;
    if (gen == 0) gen = ++ns->next_gen;

    struct epoll_event ev;
    ev.events = (uint32_t)(want_write ? EPOLLOUT : EPOLLIN);
    ev.data.u64 = ((uint64_t)gen << 32) | (uint32_t)fd;

    int op = (ns->kernel_events[fd] == 0 || ns->last_io[fd] != io)
               ? EPOLL_CTL_ADD : EPOLL_CTL_MOD;
    int rc = epoll_ctl(ns->fd, op, fd, &ev);
    if (rc < 0 && errno == EEXIST && op == EPOLL_CTL_ADD) {
      rc = epoll_ctl(ns->fd, EPOLL_CTL_MOD, fd, &ev);
    } else if (rc < 0 && errno == ENOENT && op == EPOLL_CTL_MOD) {
      rc = epoll_ctl(ns->fd, EPOLL_CTL_ADD, fd, &ev);
    }
    if (rc < 0) {
      if (errno == EBADF || errno == ENOENT) {
        ns->kernel_events[fd] = 0;
        ns->last_io[fd] = Qnil;
      }
      return Qfalse;
    }
    ns->clients[fd] = client;
    ns->last_io[fd] = io;
    ns->filters[fd] = want_bits;
    ns->kernel_events[fd] = want_bits;
    ns->gens[fd] = gen;
  }
#endif

  if ((size_t)fd + 1 > ns->max_fd) {
    ns->max_fd = (size_t)fd + 1;
  }
  return Qtrue;
}

/*
 * call-seq:
 *   selector.disarm(io, client = nil) -> true | false
 */
static VALUE ns_disarm(int argc, VALUE *argv, VALUE self)
{
  VALUE io, client;
  rb_scan_args(argc, argv, "11", &io, &client);

  puma_native_selector *ns = ns_unwrap(self);
  if (ns->fd < 0) return Qfalse;

  int fd = fast_get_fd(io);
  if (fd >= 0) {
    if ((size_t)fd >= ns->cap) return Qfalse;

    int was_armed = !NIL_P(ns->clients[fd]);

#ifdef PUMA_USE_KQUEUE
    uint8_t fbits = ns->filters[fd];
    int removed_pending = 0;
    pthread_mutex_lock(&ns->lock);
    if (ns->pending_count > 0) {
      size_t i = 0;
      while (i < ns->pending_count) {
        if ((int)ns->pending_changes[i].ident == fd) {
          ns->pending_changes[i] = ns->pending_changes[--ns->pending_count];
          removed_pending = 1;
        } else {
          i++;
        }
      }
    }
    pthread_mutex_unlock(&ns->lock);

    ns->clients[fd] = Qnil;
    ns->filters[fd] = 0;
    ns->gens[fd]++;

    if (!removed_pending && !(fbits & NS_PENDING) && (fbits & (NS_FILTER_READ | NS_FILTER_WRITE))) {
      ns_disarm_fd_kernel(ns, fd, fbits);
    }
#elif defined(PUMA_USE_EPOLL)
    if (was_armed || ns->last_io[fd] == io) {
      if (ns->kernel_events[fd] != 0) {
        epoll_ctl(ns->fd, EPOLL_CTL_DEL, fd, NULL);
        ns->kernel_events[fd] = 0;
      }
      ns->clients[fd] = Qnil;
      ns->last_io[fd] = Qnil;
      ns->filters[fd] = 0;
      ns->gens[fd]++;
      if (ns->gens[fd] == 0) ns->gens[fd]++;
    }
#endif

    return was_armed ? Qtrue : Qfalse;
  }

  /* Closed-IO fallback: scan for client so a closed timed-out socket cannot
   * leave its former fd slot occupied and cause a false :duplicate on reuse. */
  if (NIL_P(client)) return Qfalse;

  for (size_t i = 0; i < ns->max_fd; i++) {
    if (ns->clients[i] == client) {
#ifdef PUMA_USE_KQUEUE
      pthread_mutex_lock(&ns->lock);
      if (ns->pending_count > 0) {
        size_t j = 0;
        while (j < ns->pending_count) {
          if ((size_t)ns->pending_changes[j].ident == i) {
            ns->pending_changes[j] = ns->pending_changes[--ns->pending_count];
          } else {
            j++;
          }
        }
      }
      pthread_mutex_unlock(&ns->lock);

      ns->clients[i] = Qnil;
      ns->filters[i] = 0;
      ns->gens[i]++;
#elif defined(PUMA_USE_EPOLL)
      ns->clients[i] = Qnil;
      ns->filters[i] = 0;
      ns->kernel_events[i] = 0;
      ns->last_io[i] = Qnil;
      ns->gens[i]++;
      if (ns->gens[i] == 0) ns->gens[i]++;
#endif
      return Qtrue;
    }
  }

  return Qfalse;
}

#ifdef PUMA_USE_EPOLL
/*
 * Rebuild the epoll instance to purge orphaned dup'd file descriptions that
 * cannot be removed via EPOLL_CTL_DEL after close + fd reuse.
 * Returns 0 on success, -1 on error (leaving the existing ns->fd intact).
 */
static int ns_epoll_rebuild(puma_native_selector *ns)
{
  if (ns->fd < 0 || ns->evfd < 0) return -1;

  int new_epfd = epoll_create1(EPOLL_CLOEXEC);
  if (new_epfd < 0) return -1;

  struct epoll_event ev;
  ev.events = EPOLLIN;
  ev.data.u64 = (uint64_t)(uint32_t)ns->evfd; /* gen == 0 sentinel for eventfd */
  if (epoll_ctl(new_epfd, EPOLL_CTL_ADD, ns->evfd, &ev) < 0) {
    close(new_epfd);
    return -1;
  }

  for (size_t i = 0; i < ns->max_fd; i++) {
    ns->kernel_events[i] = 0;
    ns->last_io[i] = Qnil;
    if (!NIL_P(ns->clients[i])) {
      uint32_t new_gen = ++ns->next_gen;
      if (new_gen == 0) new_gen = ++ns->next_gen;
      uint8_t fbits = ns->filters[i];
      ev.events = (uint32_t)((fbits == NS_FILTER_WRITE) ? EPOLLOUT : EPOLLIN);
      ev.data.u64 = ((uint64_t)new_gen << 32) | (uint32_t)i;
      if (epoll_ctl(new_epfd, EPOLL_CTL_ADD, (int)i, &ev) == 0) {
        ns->kernel_events[i] = fbits;
        ns->gens[i] = new_gen;
      }
    }
  }

  close(ns->fd);
  ns->fd = new_epfd;
  return 0;
}
#endif

struct wait_args {
  int kfd;
  int nev;
  int err;
#ifdef PUMA_USE_KQUEUE
  puma_native_selector *ns;
  const struct kevent *changelist;
  int nchanges;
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
  wa->nev = kevent(wa->kfd, wa->changelist, wa->nchanges,
                   wa->events, NS_MAX_EVENTS, wa->ts_ptr);
  wa->err = (wa->nev < 0) ? errno : 0;
  pthread_mutex_lock(&wa->ns->lock);
  wa->ns->in_kevent = 0;
  pthread_mutex_unlock(&wa->ns->lock);
#elif defined(PUMA_USE_EPOLL)
  wa->nev = epoll_wait(wa->kfd, wa->events, NS_MAX_EVENTS, wa->timeout_ms);
  wa->err = (wa->nev < 0) ? errno : 0;
#endif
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
  wa.ns = ns;
  wa.changelist = NULL;
  wa.nchanges = 0;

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

  /* Atomically swap queued changelist into submit_changes and mark in_kevent = 1 */
retry_kevent:
  wa.changelist = NULL;
  wa.nchanges = 0;
  wa.nev = 0;
  wa.err = 0;

  pthread_mutex_lock(&ns->lock);
  if (ns->pending_count > 0) {
    struct kevent *tmp_buf = ns->submit_changes;
    size_t tmp_cap = ns->submit_cap;
    ns->submit_changes = ns->pending_changes;
    ns->submit_cap = ns->pending_cap;
    ns->pending_changes = tmp_buf;
    ns->pending_cap = tmp_cap;

    wa.changelist = ns->submit_changes;
    wa.nchanges = (int)ns->pending_count;
    ns->pending_count = 0;
  }
  ns->in_kevent = 1;
  pthread_mutex_unlock(&ns->lock);

  for (int i = 0; i < wa.nchanges; i++) {
    int cfd = (int)wa.changelist[i].ident;
    if (cfd >= 0 && (size_t)cfd < ns->cap) {
      ns->filters[cfd] &= (uint8_t)~NS_PENDING;
    }
  }
#elif defined(PUMA_USE_EPOLL)
  int64_t deadline_ns = 0;
  int retried_rebuild = 0;
  if (NIL_P(timeout_val)) {
    wa.timeout_ms = -1;
  } else {
    double sec = NUM2DBL(timeout_val);
    if (sec <= 0.0) {
      wa.timeout_ms = 0;
    } else if (sec >= 2147483.0) {
      wa.timeout_ms = INT32_MAX;
    } else {
      long ms = (long)(sec * 1000.0 + 0.5);
      if (ms <= 0) ms = 1;
      wa.timeout_ms = (int)ms;
      struct timespec now_ts;
      if (clock_gettime(CLOCK_MONOTONIC, &now_ts) == 0) {
        deadline_ns = (int64_t)now_ts.tv_sec * 1000000000LL + (int64_t)now_ts.tv_nsec +
                      (int64_t)ms * 1000000LL;
      }
    }
  }

retry_epoll:
  wa.nev = 0;
  wa.err = 0;
#endif

  rb_thread_call_without_gvl(ns_wait_nogvl, &wa, ns_ubf, ns);

  if (wa.nev <= 0) {
    if (wa.nev < 0 && wa.err != EINTR && wa.err != EBADF && wa.err != ENOENT) {
      errno = wa.err;
      rb_sys_fail("NativeSelector#select_ready");
    }
    return INT2FIX(0);
  }

  int count = 0;
#ifdef PUMA_USE_KQUEUE
  int saw_error = 0;
  int saw_wakeup = 0;
#elif defined(PUMA_USE_EPOLL)
  int saw_spurious = 0;
  int need_rebuild = 0;
  int saw_wakeup = 0;
#endif
  for (int i = 0; i < wa.nev; i++) {
#ifdef PUMA_USE_KQUEUE
    if (wa.events[i].filter == EVFILT_USER) {
      saw_wakeup = 1;
      continue;
    }
    int fd = (int)wa.events[i].ident;
    if (wa.events[i].flags & EV_ERROR) {
      /* Queued changelist fd failed (e.g. EBADF/ENOENT if closed before submit).
       * Wake the associated client so Reactor cleans it up immediately instead of
       * waiting for its timeout, while ignoring stale/already-disarmed entries. */
      if (fd >= 0 && (size_t)fd < ns->cap &&
          ns->gens[fd] == (uintptr_t)wa.events[i].udata &&
          !NIL_P(ns->clients[fd])) {
        VALUE client = ns->clients[fd];
        ns->clients[fd] = Qnil;
        ns->filters[fd] = 0;
        rb_ary_push(out_array, client);
        count++;
      }
      saw_error = 1;
      continue;
    }
    if (fd >= 0 && (size_t)fd < ns->cap) {
      VALUE client = ns->clients[fd];
      if (!NIL_P(client) && ns->gens[fd] == (uintptr_t)wa.events[i].udata) {
        ns->clients[fd] = Qnil;
        ns->filters[fd] = 0;
        rb_ary_push(out_array, client);
        count++;
      }
    }
#elif defined(PUMA_USE_EPOLL)
    uint64_t tag = wa.events[i].data.u64;
    uint32_t gen = (uint32_t)(tag >> 32);
    int fd = (int)(uint32_t)tag;
    if (gen == 0) {
      /* eventfd wakeup sentinel */
      uint64_t val;
      ssize_t r;
      do {
        r = read(ns->evfd, &val, sizeof(val));
      } while (r < 0 && errno == EINTR);
      (void)r;
      __atomic_store_n(&ns->wakeup_pending, 0, __ATOMIC_SEQ_CST);
      saw_wakeup = 1;
      continue;
    }
    if (fd >= 0 && (size_t)fd < ns->cap) {
      VALUE client = ns->clients[fd];
      if (!NIL_P(client)) {
        if (ns->gens[fd] == gen) {
          uint8_t kbits = ns->kernel_events[fd];
          ns->clients[fd] = Qnil;
          ns->filters[fd] = 0;
          if (kbits == NS_FILTER_WRITE) {
            /* Writable sockets stay continuously ready; disarm immediately to avoid spurious wakeups. */
            epoll_ctl(ns->fd, EPOLL_CTL_DEL, fd, NULL);
            ns->kernel_events[fd] = 0;
            ns->last_io[fd] = Qnil;
          }
          rb_ary_push(out_array, client);
          count++;
        } else {
          /* Mismatched generation on an active slot: an orphaned dup'd file
           * description outlived close + fd reuse. Rebuild epfd after the loop. */
          need_rebuild = 1;
        }
      } else {
        /* Spurious or stale-generation event on an unarmed fd: disarm in kernel now.
         * If EPOLL_CTL_DEL fails, an orphaned dup'd file description may still be
         * attached to epfd; rebuild epfd so level-triggered epoll_wait cannot spin. */
        int rc = epoll_ctl(ns->fd, EPOLL_CTL_DEL, fd, NULL);
        ns->kernel_events[fd] = 0;
        ns->last_io[fd] = Qnil;
        if (rc == 0) {
          saw_spurious = 1;
        } else {
          need_rebuild = 1;
        }
      }
    } else if (fd >= 0) {
      if (epoll_ctl(ns->fd, EPOLL_CTL_DEL, fd, NULL) == 0) {
        saw_spurious = 1;
      } else {
        need_rebuild = 1;
      }
    }
#endif
  }

#ifdef PUMA_USE_KQUEUE
  /* On BSD/macOS, kevent() returns immediately with only EV_ERROR entries when
   * changelist items fail (without scanning ready events). Retry once to collect
   * ready events or wait for the requested timeout. */
  if (count == 0 && saw_error && !saw_wakeup) {
    goto retry_kevent;
  }
#elif defined(PUMA_USE_EPOLL)
  int rebuilt = 0;
  if (need_rebuild && ns_epoll_rebuild(ns) == 0) {
    wa.kfd = ns->fd;
    rebuilt = 1;
  }

  if (count == 0 && !saw_wakeup && (saw_spurious || (rebuilt && !retried_rebuild))) {
    if (rebuilt) retried_rebuild = 1;
    if (wa.timeout_ms > 0 && deadline_ns > 0) {
      struct timespec now_ts;
      if (clock_gettime(CLOCK_MONOTONIC, &now_ts) == 0) {
        int64_t now_ns = (int64_t)now_ts.tv_sec * 1000000000LL + (int64_t)now_ts.tv_nsec;
        int64_t rem_ns = deadline_ns - now_ns;
        if (rem_ns <= 0) {
          return INT2FIX(0);
        }
        int64_t rem_ms = (rem_ns + 999999LL) / 1000000LL;
        wa.timeout_ms = rem_ms > INT32_MAX ? INT32_MAX : (int)rem_ms;
      }
    }
    goto retry_epoll;
  }
#endif

  return INT2FIX(count);
}

static VALUE ns_wakeup(VALUE self)
{
  puma_native_selector *ns = ns_unwrap(self);
#ifdef PUMA_USE_EPOLL
  if (ns->fd >= 0 && ns->evfd >= 0 &&
      __atomic_exchange_n(&ns->wakeup_pending, 1, __ATOMIC_SEQ_CST) == 0) {
    ns_wakeup_raw(ns);
  }
#else
  ns_wakeup_raw(ns);
#endif
  return Qnil;
}

static VALUE ns_drain_all(VALUE self)
{
  puma_native_selector *ns = ns_unwrap(self);
  VALUE ary = rb_ary_new();

#ifdef PUMA_USE_KQUEUE
  pthread_mutex_lock(&ns->lock);
  ns->pending_count = 0;
  pthread_mutex_unlock(&ns->lock);
#endif

  for (size_t fd = 0; fd < ns->max_fd; fd++) {
    VALUE client = ns->clients[fd];
    if (!NIL_P(client)) {
      rb_ary_push(ary, client);
#ifdef PUMA_USE_KQUEUE
      if (!(ns->filters[fd] & NS_PENDING)) {
        ns_disarm_fd_kernel(ns, (int)fd, ns->filters[fd]);
      }
      ns->gens[fd]++;
#endif
      ns->clients[fd] = Qnil;
      ns->filters[fd] = 0;
    }
#ifdef PUMA_USE_EPOLL
    if (ns->kernel_events[fd] != 0) {
      if (ns->fd >= 0) {
        epoll_ctl(ns->fd, EPOLL_CTL_DEL, (int)fd, NULL);
      }
      ns->kernel_events[fd] = 0;
    }
    if (!NIL_P(ns->last_io[fd])) {
      ns->last_io[fd] = Qnil;
    }
    ns->gens[fd]++;
    if (ns->gens[fd] == 0) ns->gens[fd]++;
#endif
  }
  ns->max_fd = 0;
  return ary;
}

static VALUE ns_close(VALUE self)
{
  puma_native_selector *ns = ns_unwrap(self);
#ifdef PUMA_USE_KQUEUE
  pthread_mutex_lock(&ns->lock);
  ns->pending_count = 0;
  pthread_mutex_unlock(&ns->lock);
#endif
  ns_close_fds(ns);
  for (size_t i = 0; i < ns->max_fd; i++) {
    ns->clients[i] = Qnil;
    ns->filters[i] = 0;
#ifdef PUMA_USE_KQUEUE
    ns->gens[i]++;
#elif defined(PUMA_USE_EPOLL)
    ns->last_io[i] = Qnil;
    ns->kernel_events[i] = 0;
    ns->gens[i]++;
    if (ns->gens[i] == 0) ns->gens[i]++;
#endif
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
  rb_define_method(cNativeSelector, "disarm", ns_disarm, -1);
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
