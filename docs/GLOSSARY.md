# Puma

Puma is a threaded, optionally multi-process HTTP server for Ruby Rack applications. This glossary fixes the words used for its processes, request flow, restarts and operations.

## Processes

**Mode**:
Whether Puma runs as one process (single mode) or as a master with forked workers (cluster mode).
_Avoid_: Clustered mode, multi-process mode

**Master**:
In cluster mode, the process that loads configuration, owns the listeners and forks and supervises workers. It never serves requests.
_Avoid_: Parent, primary, main process

**Worker**:
A child process forked in cluster mode that serves requests with its own thread pool. Always a process, never a thread.
_Avoid_: Child, worker process (redundant), worker thread

**Worker index**:
A worker's stable slot number in the cluster (0 to workers - 1), kept when the worker in that slot is replaced.
_Avoid_: Worker ID, worker number

**Worker 0**:
In fork-worker mode, the worker that every other worker is forked from.
_Avoid_: Seed worker

**Mold**:
In mold-worker mode, a former worker promoted to stop serving requests and do nothing but fork new workers.
_Avoid_: Template worker, zygote

**Phase**:
A generation number for the cluster that increases with each phased restart or refork. A worker whose phase differs from the master's is an old worker waiting to be replaced.
_Avoid_: Generation, version

**Preload**:
Loading the application in the master before forking, so workers share its memory through copy-on-write.
_Avoid_: Eager load

**Prune bundler**:
Starting the master without the application's bundle loaded, so each newly booted worker can load a different bundle.

**Worker check-in**:
A worker's periodic status report to the master. A worker that misses check-ins for longer than the worker timeout is treated as hung and killed.
_Avoid_: Heartbeat, ping

**Worker culling**:
Choosing which workers to stop when the worker count is reduced.

## Requests

**Listener**:
A bound TCP, SSL or UNIX socket that Puma accepts connections from.
_Avoid_: Bind (for the socket itself; a bind is the configured address)

**Bind**:
A configured address, written as a URI, that Puma turns into a listener.

**Socket backlog**:
The kernel's queue of connections that have arrived on a listener but have not been accepted yet.
_Avoid_: Backlog (unqualified), accept queue

**Backlog**:
Connections a process has accepted that are waiting for a free thread. This is the value reported in stats.
_Avoid_: Queue depth, todo queue

**Connection**:
One accepted client socket. Keep-alive lets it carry many requests.
_Avoid_: Client, request (they are not the same thing)

**Reactor**:
The single thread in each process that holds connections whose request hasn't fully arrived, including idle keep-alive connections, and returns them to the backlog once it has.
_Avoid_: Event loop, selector

**Queue requests**:
The mode, on by default, in which the reactor buffers requests before they reach a thread. With it off, threads read requests themselves.

**Thread pool**:
The bounded set of threads in a process that run the application for each request. Its size is set by min and max threads.
_Avoid_: Worker pool

**Thread**:
One member of a thread pool that serves one request at a time.
_Avoid_: Worker, worker thread

**IO thread**:
A thread whose current request the application has marked as IO-bound, so the thread pool may grow past its maximum up to the configured IO thread allowance.
_Avoid_: Extra thread, overflow thread

**Busy threads**:
Threads currently serving a request plus connections in the backlog, which measures how loaded a process is.

**Wait for less busy worker**:
A short delay before a busy worker accepts a new connection, so idle workers in the same cluster get it first.

**Out-of-band hook**:
User code that runs in a worker when all of its threads are idle, between requests.
_Avoid_: Idle hook, OOB GC

**Lowlevel error handler**:
User code that builds the response when the application raises, or when Puma fails outside the application.
_Avoid_: Error app, rescue handler

## Lifecycle and restarts

**Hot restart**:
Restarting by having the master re-exec itself while keeping its listeners open. Configuration, application and Puma itself are all reloaded. Triggered by `USR2`.
_Avoid_: Full restart, rolling restart

**Phased restart**:
Replacing workers one at a time while the master keeps running, so the application can be upgraded without dropping capacity. Triggered by `USR1`. Cluster mode only.
_Avoid_: Rolling restart, graceful restart

**Refork**:
In fork-worker or mold-worker mode, replacing workers by forking them again from worker 0 or a newly promoted mold, so they share that process's warmed-up memory. Triggered by `URG`.
_Avoid_: Re-fork restart

**Fork-worker mode**:
Cluster mode in which workers are forked from worker 0 rather than from the master.

**Mold-worker mode**:
Cluster mode in which workers are forked from a mold, and the mold is replaced at configured request thresholds.

**Hook**:
User code registered in the configuration that Puma runs at a named lifecycle point, such as before a fork or after a worker boots.
_Avoid_: Callback

**Graceful shutdown**:
Stopping after in-flight requests are finished and idle keep-alive connections are closed.

**Force shutdown**:
Killing threads that are still serving requests once the force-shutdown deadline passes during a stop.

**Idle timeout**:
Shutting the server down after it has received no requests for a set time.

## Operations

**Control server**:
An optional HTTP endpoint, separate from the application, that reports stats and accepts commands like restart and stop. It is guarded by a token.
_Avoid_: Status server, status app, admin server

**pumactl**:
The command-line client that controls a running Puma through the control server, or by sending signals when there is no control server.

**State file**:
A file Puma writes with its pid and control server details so that pumactl can find a running instance.
_Avoid_: Pidfile (a separate, pid-only file)

**Stats**:
The snapshot of a server's runtime counters (threads, backlog, requests and per-worker status) exposed through the control server and `Puma.stats`.
_Avoid_: Metrics, status

**Plugin**:
A named extension loaded from the configuration that can add configuration and run background work alongside the server.

**Launcher**:
The top-level object that owns a running Puma instance: configuration, listeners, signal handling and restarts.

**Runner**:
The mode-specific driver that the launcher delegates to: one for single mode and one for cluster mode.
