# Architecture

## Overview

![https://bit.ly/2iJuFky](images/puma-general-arch.png)

Puma is a threaded Ruby HTTP application server processing requests across a TCP
and/or UNIX socket.


Puma processes (there can be one or many) accept connections from the socket and
put them in the backlog, where an available thread will pick them up (in the
[`ThreadPool`](../lib/puma/thread_pool.rb) class). Connections that are still
waiting for request data are buffered by the reactor (in the
[`Reactor`](../lib/puma/reactor.rb) class) so they don't tie up a thread.

Puma works in two main modes: cluster and single. In single mode, only one Puma
process boots. In cluster mode, a `master` process is booted, which prepares
(and may boot) the application and then uses the `fork()` system call to create
one or more _workers_. The workers all listen to the same socket. The `master`
process does not listen to the socket or process requests - its purpose is
primarily to manage and listen for UNIX signals and possibly kill or boot
workers.

A _worker_ is always a process. The threads created by Puma's
[`ThreadPool`](../lib/puma/thread_pool.rb) are just _threads_. See
[GLOSSARY.md](../GLOSSARY.md) for the terms used throughout these docs.

## How Requests Work

![https://bit.ly/2zwzhEK](images/puma-connection-flow.png)

* Upon startup, Puma listens on a TCP or UNIX socket.
  * The socket backlog is configured with a default of 1024, but the actual
    value is capped by the `net.core.somaxconn` sysctl value. The socket
    backlog determines the size of the kernel's queue for unaccepted
    connections. If it is full, the operating system is not accepting new
    connections.
  * The socket backlog is distinct from the `backlog` reported by
    `Puma.stats` or the control server, which is the number of connections a
    process has accepted that are waiting for a thread from the
    [`ThreadPool`](../lib/puma/thread_pool.rb).
* A server thread accepts connections from the socket and pushes them into the
  backlog.
  * In cluster mode, a busy worker briefly delays accepting so that less busy
    workers pick up the connection first (`wait_for_less_busy_worker`).
* Threads pop connections off the backlog for processing.
  * The thread reads the request. If the full request hasn't arrived yet, it
    hands the connection to the reactor and moves on.
  * The reactor is a single, separate thread (created by the
    [`Reactor`](../lib/puma/reactor.rb) class) that waits for the rest of the
    request to arrive, then pushes the connection back into the backlog.
    * Puma exposes the time spent waiting for the HTTP request body to be
      received to the Rack app as `env['puma.request_body_wait']`
      (milliseconds).
  * The thread processes the request via `call`ing the configured Rack
    application. The Rack application generates the HTTP response.
  * The thread writes the response to the connection. While Puma buffers
    requests via the reactor, it does not use a separate thread for responses.
  * Once done, the thread becomes available to process another connection in the
    backlog. Idle keep-alive connections go back to the reactor to wait for
    their next request.

### `queue_requests`

![https://bit.ly/2zxCJ1Z](images/puma-connection-flow-no-reactor.png)

The `queue_requests` option is `true` by default, enabling the reactor used to
buffer requests as described above.

If set to `false`, no reactor runs. Puma only accepts a connection when a thread
is free, and that thread synchronously does any waiting necessary to read the
HTTP request from the socket.
