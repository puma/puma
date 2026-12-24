-------------------------- MODULE ClientLifecycle --------------------------
EXTENDS Naturals, FiniteSets, Sequences

(*
 * Bounded TLA+ model of Puma::Client ownership, handoff, buffer/socket
 * lifecycle, and shutdown ordering across:
 *   - Accept loop  : Server#handle_servers (lib/puma/server.rb)
 *   - Workers      : Server#process_client & Response#handle_request
 *                    (lib/puma/server.rb, lib/puma/response.rb)
 *   - Reactor      : Reactor#add, Reactor#select_loop, Reactor#wakeup!,
 *                    Reactor#shutdown (lib/puma/reactor.rb)
 *                    and Server#reactor_wakeup, Server#hand_to_thread_pool
 *   - ThreadPool   : ThreadPool#<< & ThreadPool#shutdown (lib/puma/thread_pool.rb)
 *
 * Unlike ThreadPool.tla (which models abstract job IDs to verify pool
 * scheduling, capacity, resize, trim, reap, OOB, and forced shutdown),
 * this spec preserves Client object identity across handoffs and splits
 * non-atomic post-handoff actions (such as process_client's `ensure`
 * running `client.io_buffer.reset` after `@thread_pool << client` or
 * `@reactor.add client`, and Reactor#wakeup! calling `@selector.deregister`
 * before `@block.call(client)`).
 *
 * Feature flags (elements of Features):
 *   "KeepAliveRequeue" - keep-alive pipelined requeue via @thread_pool << client
 *   "Reactor"          - queue_requests / Reactor buffering and keep-alive wait
 *   "Shutdown"         - graceful Server -> Reactor -> ThreadPool shutdown
 *   "DrainOnShutdown"  - drain_on_shutdown accepting connections while stopping
 *   "AsyncHijack"      - Rack :async / full hijack responses
 *)

CONSTANTS MaxClients, MaxWorkers, Features

Clients == 1..MaxClients
Workers == 1..MaxWorkers

VARIABLES acceptPC, queueRequests, poolShutdown, poolQueue,
          reactorInputClosed, reactorInput, reactorReg, reactorPC,
          rclient, rhandedToPool,
          wpc, wclient, wclose,
          clientState, bufferState,
          requeueViolations, doubleClose, useAfterClose,
          deregisterAfterClose, pushAfterShutdown

vars == <<acceptPC, queueRequests, poolShutdown, poolQueue,
          reactorInputClosed, reactorInput, reactorReg, reactorPC,
          rclient, rhandedToPool,
          wpc, wclient, wclose,
          clientState, bufferState,
          requeueViolations, doubleClose, useAfterClose,
          deregisterAfterClose, pushAfterShutdown>>

UseReactor == "Reactor" \in Features
ShuttingDown == acceptPC \in {"stopping", "shutting_down_reactor", "shutting_down_pool", "done"}

CountInSeq(seq, elem) ==
  Cardinality({i \in DOMAIN seq : seq[i] = elem})

\* Workers that currently own client c (excludes ensure_reset when wclose = FALSE,
\* because ownership was already transferred in that state).
OwnersOf(c) ==
  {w \in Workers : wclient[w] = c /\ (wpc[w] # "ensure_reset" \/ wclose[w])}

ActiveWriters(c) ==
  {w \in Workers : wclient[w] = c /\ wpc[w] \in {"writing_response", "writing_last_response"}}

Init ==
  /\ acceptPC = "running"
  /\ queueRequests = UseReactor
  /\ poolShutdown = FALSE
  /\ poolQueue = <<>>
  /\ reactorInputClosed = ~UseReactor
  /\ reactorInput = <<>>
  /\ reactorReg = {}
  /\ reactorPC = IF UseReactor THEN "loop" ELSE "stopped"
  /\ rclient = 0
  /\ rhandedToPool = FALSE
  /\ wpc = [w \in Workers |-> "idle"]
  /\ wclient = [w \in Workers |-> 0]
  /\ wclose = [w \in Workers |-> FALSE]
  /\ clientState = [c \in Clients |-> "free"]
  /\ bufferState = [c \in Clients |-> "clean"]
  /\ requeueViolations = FALSE
  /\ doubleClose = FALSE
  /\ useAfterClose = FALSE
  /\ deregisterAfterClose = FALSE
  /\ pushAfterShutdown = FALSE

\* ---------------------------------------------------------------------------
\* Accept loop: Server#handle_servers
\* ---------------------------------------------------------------------------

AcceptClient(c) ==
  /\ acceptPC = "running" \/ (acceptPC = "stopping" /\ "DrainOnShutdown" \in Features)
  /\ clientState[c] = "free"
  /\ clientState' = [clientState EXCEPT ![c] = "open"]
  /\ IF poolShutdown
       THEN /\ pushAfterShutdown' = TRUE
            /\ UNCHANGED poolQueue
       ELSE /\ poolQueue' = Append(poolQueue, c)
            /\ UNCHANGED pushAfterShutdown
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown,
                 reactorInputClosed, reactorInput, reactorReg, reactorPC,
                 rclient, rhandedToPool, wpc, wclient, wclose,
                 bufferState, requeueViolations, doubleClose, useAfterClose,
                 deregisterAfterClose>>

BeginStop ==
  /\ "Shutdown" \in Features
  /\ acceptPC = "running"
  /\ acceptPC' = "stopping"
  /\ UNCHANGED <<queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput, reactorReg, reactorPC,
                 rclient, rhandedToPool, wpc, wclient, wclose,
                 clientState, bufferState, requeueViolations, doubleClose,
                 useAfterClose, deregisterAfterClose, pushAfterShutdown>>

\* Server#handle_servers: @queue_requests = false; @reactor.shutdown
BeginReactorShutdown ==
  /\ acceptPC = "stopping"
  /\ IF UseReactor
       THEN /\ queueRequests' = FALSE
            /\ reactorInputClosed' = TRUE
            /\ acceptPC' = "shutting_down_reactor"
            /\ UNCHANGED poolShutdown
       ELSE /\ acceptPC' = "shutting_down_pool"
            /\ poolShutdown' = TRUE
            /\ UNCHANGED <<queueRequests, reactorInputClosed>>
  /\ UNCHANGED <<poolQueue, reactorInput, reactorReg, reactorPC,
                 rclient, rhandedToPool, wpc, wclient, wclose,
                 clientState, bufferState, requeueViolations, doubleClose,
                 useAfterClose, deregisterAfterClose, pushAfterShutdown>>

\* Server#handle_servers -> graceful_shutdown -> @thread_pool.shutdown
BeginPoolShutdown ==
  /\ acceptPC = "shutting_down_reactor"
  /\ reactorPC = "stopped"
  /\ acceptPC' = "shutting_down_pool"
  /\ poolShutdown' = TRUE
  /\ UNCHANGED <<queueRequests, poolQueue,
                 reactorInputClosed, reactorInput, reactorReg, reactorPC,
                 rclient, rhandedToPool, wpc, wclient, wclose,
                 clientState, bufferState, requeueViolations, doubleClose,
                 useAfterClose, deregisterAfterClose, pushAfterShutdown>>

FinishPoolShutdown ==
  /\ acceptPC = "shutting_down_pool"
  /\ poolQueue = <<>>
  /\ \A w \in Workers : wpc[w] = "idle"
  /\ acceptPC' = "done"
  /\ UNCHANGED <<queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput, reactorReg, reactorPC,
                 rclient, rhandedToPool, wpc, wclient, wclose,
                 clientState, bufferState, requeueViolations, doubleClose,
                 useAfterClose, deregisterAfterClose, pushAfterShutdown>>

\* ---------------------------------------------------------------------------
\* Worker thread: Server#process_client & Response#handle_request
\* ---------------------------------------------------------------------------

WorkerPop(w) ==
  /\ wpc[w] = "idle"
  /\ Len(poolQueue) > 0
  /\ LET c == Head(poolQueue)
     IN /\ poolQueue' = Tail(poolQueue)
        /\ wpc' = [wpc EXCEPT ![w] = "received"]
        /\ wclient' = [wclient EXCEPT ![w] = c]
        /\ wclose' = [wclose EXCEPT ![w] = TRUE]
        /\ useAfterClose' = (useAfterClose \/ clientState[c] # "open")
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown,
                 reactorInputClosed, reactorInput, reactorReg, reactorPC,
                 rclient, rhandedToPool, clientState, bufferState,
                 requeueViolations, doubleClose, deregisterAfterClose,
                 pushAfterShutdown>>

\* Server#process_client: initial `@queue_requests && !client.eagerly_finish` -> `@reactor.add client`
\* `ensure` runs `client.io_buffer.reset` before `@reactor.add(client)` transfers ownership.
\* Note: `@queue_requests` is read outside `@reactor`'s queue lock, so `@reactor.shutdown`
\* may close `@input` between checking `@queue_requests` and calling `@reactor.add(client)`.
WorkerInitialReactorAdd(w) ==
  /\ UseReactor
  /\ wpc[w] = "received"
  /\ LET c == wclient[w]
     IN IF ~reactorInputClosed
          THEN /\ queueRequests
               /\ reactorInput' = Append(reactorInput, c)
               /\ wpc' = [wpc EXCEPT ![w] = "idle"]
               /\ wclient' = [wclient EXCEPT ![w] = 0]
               /\ wclose' = [wclose EXCEPT ![w] = FALSE]
               /\ UNCHANGED bufferState
          ELSE /\ UNCHANGED <<reactorInput, wclient, wclose>>
               /\ wpc' = [wpc EXCEPT ![w] = "writing_response"]
               /\ bufferState' = [bufferState EXCEPT ![c] = IF @ = "corrupted" THEN "corrupted" ELSE "writing"]
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorReg, reactorPC,
                 rclient, rhandedToPool, clientState,
                 requeueViolations, doubleClose, useAfterClose,
                 deregisterAfterClose, pushAfterShutdown>>

\* Server#process_client -> handle_request -> prepare_response (writes headers to io_buffer)
WorkerStartRequest(w) ==
  /\ wpc[w] = "received"
  /\ LET c == wclient[w]
     IN /\ wpc' = [wpc EXCEPT ![w] = "writing_response"]
        /\ bufferState' = [bufferState EXCEPT ![c] = IF @ = "corrupted" THEN "corrupted" ELSE "writing"]
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput, reactorReg, reactorPC,
                 rclient, rhandedToPool, wclient, wclose, clientState,
                 requeueViolations, doubleClose, useAfterClose,
                 deregisterAfterClose, pushAfterShutdown>>

\* Response#handle_request finishes and returns :close
WorkerFinishClose(w) ==
  /\ wpc[w] \in {"writing_response", "writing_last_response"}
  /\ LET c == wclient[w]
     IN /\ wpc' = [wpc EXCEPT ![w] = "ensure_reset"]
        /\ wclose' = [wclose EXCEPT ![w] = TRUE]
        /\ bufferState' = [bufferState EXCEPT ![c] = IF @ = "corrupted" THEN "corrupted" ELSE "clean"]
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput, reactorReg, reactorPC,
                 rclient, rhandedToPool, wclient, clientState,
                 requeueViolations, doubleClose, useAfterClose,
                 deregisterAfterClose, pushAfterShutdown>>

\* Response#handle_request finishes and returns :async (hijack)
WorkerFinishAsync(w) ==
  /\ "AsyncHijack" \in Features
  /\ wpc[w] \in {"writing_response", "writing_last_response"}
  /\ LET c == wclient[w]
     IN /\ wpc' = [wpc EXCEPT ![w] = "ensure_reset"]
        /\ wclose' = [wclose EXCEPT ![w] = FALSE]
        /\ clientState' = [clientState EXCEPT ![c] = "async"]
        /\ bufferState' = [bufferState EXCEPT ![c] = IF @ = "corrupted" THEN "corrupted" ELSE "clean"]
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput, reactorReg, reactorPC,
                 rclient, rhandedToPool, wclient,
                 requeueViolations, doubleClose, useAfterClose,
                 deregisterAfterClose, pushAfterShutdown>>

\* Response#handle_request finishes and returns :keep_alive; client.reset runs
WorkerFinishKeepAlive(w) ==
  /\ wpc[w] = "writing_response"
  /\ LET c == wclient[w]
     IN /\ wpc' = [wpc EXCEPT ![w] = "keep_alive"]
        /\ bufferState' = [bufferState EXCEPT ![c] = IF @ = "corrupted" THEN "corrupted" ELSE "clean"]
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput, reactorReg, reactorPC,
                 rclient, rhandedToPool, wclient, wclose, clientState,
                 requeueViolations, doubleClose, useAfterClose,
                 deregisterAfterClose, pushAfterShutdown>>

\* Server#process_client: keep-alive inline loop (`@thread_pool.waiting > 0`)
\* Once @thread_pool.shutdown starts, idle workers are woken and exit, so waiting drops to 0.
WorkerKeepAliveInline(w) ==
  /\ wpc[w] = "keep_alive"
  /\ ~poolShutdown
  /\ \E other \in Workers : wpc[other] = "idle"
  /\ LET c == wclient[w]
     IN /\ wpc' = [wpc EXCEPT ![w] = "writing_response"]
        /\ bufferState' = [bufferState EXCEPT ![c] = IF @ = "corrupted" THEN "corrupted" ELSE "writing"]
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput, reactorReg, reactorPC,
                 rclient, rhandedToPool, wclient, wclose, clientState,
                 requeueViolations, doubleClose, useAfterClose,
                 deregisterAfterClose, pushAfterShutdown>>

\* Server#process_client: keep-alive requeue (`next_action = :requeue` -> `@thread_pool << client`)
\* `ensure` runs `client.io_buffer.reset` before `@thread_pool << client` transfers ownership.
\* NOTE: `@thread_pool.waiting > 0` is read without @mutex, so waiting may have changed
\* by the time `@thread_pool.with_mutex` is entered; we allow requeue whenever enabled.
WorkerKeepAliveRequeue(w) ==
  /\ "KeepAliveRequeue" \in Features
  /\ wpc[w] = "keep_alive"
  /\ LET c == wclient[w]
     IN IF ~ShuttingDown
          THEN IF poolShutdown
                 THEN /\ pushAfterShutdown' = TRUE
                      /\ wpc' = [wpc EXCEPT ![w] = "ensure_reset"]
                      /\ UNCHANGED <<poolQueue, wclient, wclose>>
                 ELSE /\ poolQueue' = Append(poolQueue, c)
                      /\ wpc' = [wpc EXCEPT ![w] = "idle"]
                      /\ wclient' = [wclient EXCEPT ![w] = 0]
                      /\ wclose' = [wclose EXCEPT ![w] = FALSE]
                      /\ UNCHANGED pushAfterShutdown
          ELSE /\ wpc' = [wpc EXCEPT ![w] = "ensure_reset"]
               /\ UNCHANGED <<poolQueue, wclient, wclose, pushAfterShutdown>>
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown,
                 reactorInputClosed, reactorInput, reactorReg, reactorPC,
                 rclient, rhandedToPool, clientState, bufferState,
                 requeueViolations, doubleClose, useAfterClose,
                 deregisterAfterClose>>

\* Server#process_client: keep-alive wait (`@queue_requests && @reactor.add(client)` inside the request loop)
\* `@queue_requests` is read outside `@reactor`'s queue lock, so `@reactor.add` may
\* observe a closed `@input` queue and return false (falling back to close, or to
\* WorkerKeepAliveFinishOnShutdown when a request is partly read).
WorkerKeepAliveReactorAdd(w) ==
  /\ UseReactor
  /\ wpc[w] = "keep_alive"
  /\ LET c == wclient[w]
     IN IF ~reactorInputClosed
          THEN /\ queueRequests
               /\ reactorInput' = Append(reactorInput, c)
               /\ wpc' = [wpc EXCEPT ![w] = "idle"]
               /\ wclient' = [wclient EXCEPT ![w] = 0]
               /\ wclose' = [wclose EXCEPT ![w] = FALSE]
          ELSE /\ wpc' = [wpc EXCEPT ![w] = "ensure_reset"]
               /\ UNCHANGED <<reactorInput, wclient, wclose>>
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorReg, reactorPC,
                 rclient, rhandedToPool, clientState, bufferState,
                 requeueViolations, doubleClose, useAfterClose,
                 deregisterAfterClose, pushAfterShutdown>>

\* Server#process_client: keep-alive during shutdown with a partly read request that the
\* reactor cannot take (`shutting_down? && !client.can_close?`) -> `client.finish` on this thread.
\* Response#handle_request returns :close while shutting down, so this is the last response.
WorkerKeepAliveFinishOnShutdown(w) ==
  /\ wpc[w] = "keep_alive"
  /\ ShuttingDown
  /\ ~queueRequests \/ reactorInputClosed
  /\ LET c == wclient[w]
     IN /\ wpc' = [wpc EXCEPT ![w] = "writing_last_response"]
        /\ bufferState' = [bufferState EXCEPT ![c] = IF @ = "corrupted" THEN "corrupted" ELSE "writing"]
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput, reactorReg, reactorPC,
                 rclient, rhandedToPool, wclient, wclose, clientState,
                 requeueViolations, doubleClose, useAfterClose,
                 deregisterAfterClose, pushAfterShutdown>>

\* Server#process_client: keep-alive without next request and without @queue_requests -> close
WorkerKeepAliveClose(w) ==
  /\ wpc[w] = "keep_alive"
  /\ ~queueRequests
  /\ wpc' = [wpc EXCEPT ![w] = "ensure_reset"]
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput, reactorReg, reactorPC,
                 rclient, rhandedToPool, wclient, wclose, clientState,
                 bufferState, requeueViolations, doubleClose, useAfterClose,
                 deregisterAfterClose, pushAfterShutdown>>

\* Server#process_client ensure block:
\*   client.io_buffer.reset
\*   close_client_safely(client) if close_socket
WorkerEnsureReset(w) ==
  /\ wpc[w] = "ensure_reset"
  /\ LET c == wclient[w]
         corrupted == bufferState[c] = "writing"
         \* Mutating client.io_buffer after handing ownership away
         postHandoff == ~wclose[w] /\ clientState[c] # "async"
     IN /\ bufferState' = IF corrupted
                            THEN [bufferState EXCEPT ![c] = "corrupted"]
                            ELSE bufferState
        /\ requeueViolations' = (requeueViolations \/ postHandoff)
        /\ IF wclose[w]
             THEN /\ doubleClose' = (doubleClose \/ clientState[c] = "closed")
                  /\ clientState' = [clientState EXCEPT ![c] = "closed"]
             ELSE UNCHANGED <<doubleClose, clientState>>
        /\ wpc' = [wpc EXCEPT ![w] = "idle"]
        /\ wclient' = [wclient EXCEPT ![w] = 0]
        /\ wclose' = [wclose EXCEPT ![w] = FALSE]
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput, reactorReg, reactorPC,
                 rclient, rhandedToPool, useAfterClose, deregisterAfterClose,
                 pushAfterShutdown>>

\* ---------------------------------------------------------------------------
\* Reactor thread: Reactor#select_loop, Reactor#wakeup!, Server#reactor_wakeup
\* ---------------------------------------------------------------------------

\* Reactor#select_loop: client = @input.pop; register(client) if client.io_ok?
ReactorPopInput ==
  /\ UseReactor
  /\ reactorPC = "loop"
  /\ Len(reactorInput) > 0
  /\ LET c == Head(reactorInput)
     IN /\ reactorInput' = Tail(reactorInput)
        /\ reactorReg' = IF clientState[c] = "open"
                           THEN reactorReg \cup {c}
                           ELSE reactorReg
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorPC, rclient, rhandedToPool,
                 wpc, wclient, wclose, clientState, bufferState,
                 requeueViolations, doubleClose, useAfterClose,
                 deregisterAfterClose, pushAfterShutdown>>

\* Reactor#wakeup!: `@selector.deregister client.to_io` and `delete_timeout(client)`
\* Runs BEFORE `@block.call(client)` hands `client` to ThreadPool.
ReactorDeregister(c) ==
  /\ UseReactor
  /\ reactorPC = "loop"
  /\ c \in reactorReg
  /\ deregisterAfterClose' =
       (deregisterAfterClose \/ clientState[c] = "closed")
  /\ reactorReg' = reactorReg \ {c}
  /\ reactorPC' = "waking_callback"
  /\ rclient' = c
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput, rhandedToPool,
                 wpc, wclient, wclose, clientState, bufferState,
                 requeueViolations, doubleClose, useAfterClose,
                 pushAfterShutdown>>

\* Reactor#wakeup!: @block.call(c) -> Server#reactor_wakeup -> hand_to_thread_pool(c)
ReactorWakeupToPool ==
  /\ UseReactor
  /\ reactorPC = "waking_callback"
  /\ LET c == rclient
     IN IF poolShutdown
          THEN \* hand_to_thread_pool rescues RuntimeError and calls close_client_safely(c)
               /\ pushAfterShutdown' = TRUE
               /\ doubleClose' = (doubleClose \/ clientState[c] = "closed")
               /\ clientState' = [clientState EXCEPT ![c] = "closed"]
               /\ UNCHANGED poolQueue
          ELSE /\ poolQueue' = Append(poolQueue, c)
               /\ UNCHANGED <<pushAfterShutdown, doubleClose, clientState>>
  /\ reactorPC' = "loop"
  /\ rclient' = 0
  /\ rhandedToPool' = FALSE
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown,
                 reactorInputClosed, reactorInput, reactorReg,
                 wpc, wclient, wclose, bufferState, requeueViolations,
                 useAfterClose, deregisterAfterClose>>

\* Reactor#wakeup!: @block.call(c) -> timeout! / EOFError -> close_client_safely(c)
ReactorWakeupClose ==
  /\ UseReactor
  /\ reactorPC = "waking_callback"
  /\ doubleClose' = (doubleClose \/ clientState[rclient] = "closed")
  /\ clientState' = [clientState EXCEPT ![rclient] = "closed"]
  /\ reactorPC' = "loop"
  /\ rclient' = 0
  /\ rhandedToPool' = FALSE
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput, reactorReg,
                 wpc, wclient, wclose, bufferState, requeueViolations,
                 useAfterClose, deregisterAfterClose, pushAfterShutdown>>

\* Reactor#wakeup!: @block.call(c) returns false -> register(c) (only when not shutting down)
ReactorWakeupReregister ==
  /\ UseReactor
  /\ reactorPC = "waking_callback"
  /\ queueRequests
  /\ reactorReg' = reactorReg \cup {rclient}
  /\ reactorPC' = "loop"
  /\ rclient' = 0
  /\ rhandedToPool' = FALSE
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput,
                 wpc, wclient, wclose, clientState, bufferState,
                 requeueViolations, doubleClose, useAfterClose,
                 deregisterAfterClose, pushAfterShutdown>>

\* Reactor#select_loop: exit `until @input.closed? && @input.empty?`
ReactorEnterShutdownDrain ==
  /\ UseReactor
  /\ reactorPC = "loop"
  /\ reactorInputClosed
  /\ reactorInput = <<>>
  /\ reactorPC' = "draining_shutdown"
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput, reactorReg,
                 rclient, rhandedToPool, wpc, wclient, wclose,
                 clientState, bufferState, requeueViolations, doubleClose,
                 useAfterClose, deregisterAfterClose, pushAfterShutdown>>

\* Reactor#select_loop shutdown drain: `@timeouts.each_key(&@block)`
ReactorShutdownDrainToPool(c) ==
  /\ UseReactor
  /\ reactorPC = "draining_shutdown"
  /\ c \in reactorReg
  /\ reactorReg' = reactorReg \ {c}
  /\ IF poolShutdown
       THEN /\ pushAfterShutdown' = TRUE
            /\ doubleClose' = (doubleClose \/ clientState[c] = "closed")
            /\ clientState' = [clientState EXCEPT ![c] = "closed"]
            /\ UNCHANGED poolQueue
       ELSE /\ poolQueue' = Append(poolQueue, c)
            /\ UNCHANGED <<pushAfterShutdown, doubleClose, clientState>>
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown,
                 reactorInputClosed, reactorInput, reactorPC,
                 rclient, rhandedToPool, wpc, wclient, wclose,
                 bufferState, requeueViolations, useAfterClose,
                 deregisterAfterClose>>

ReactorShutdownDrainClose(c) ==
  /\ UseReactor
  /\ reactorPC = "draining_shutdown"
  /\ c \in reactorReg
  /\ reactorReg' = reactorReg \ {c}
  /\ doubleClose' = (doubleClose \/ clientState[c] = "closed")
  /\ clientState' = [clientState EXCEPT ![c] = "closed"]
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput, reactorPC,
                 rclient, rhandedToPool, wpc, wclient, wclose,
                 bufferState, requeueViolations, useAfterClose,
                 deregisterAfterClose, pushAfterShutdown>>

ReactorFinishShutdown ==
  /\ UseReactor
  /\ reactorPC = "draining_shutdown"
  /\ reactorReg = {}
  /\ reactorPC' = "stopped"
  /\ UNCHANGED <<acceptPC, queueRequests, poolShutdown, poolQueue,
                 reactorInputClosed, reactorInput, reactorReg,
                 rclient, rhandedToPool, wpc, wclient, wclose,
                 clientState, bufferState, requeueViolations, doubleClose,
                 useAfterClose, deregisterAfterClose, pushAfterShutdown>>

Next ==
  \/ \E c \in Clients : AcceptClient(c)
  \/ BeginStop
  \/ BeginReactorShutdown
  \/ BeginPoolShutdown
  \/ FinishPoolShutdown
  \/ \E w \in Workers :
       \/ WorkerPop(w)
       \/ WorkerInitialReactorAdd(w)
       \/ WorkerStartRequest(w)
       \/ WorkerFinishClose(w)
       \/ WorkerFinishAsync(w)
       \/ WorkerFinishKeepAlive(w)
       \/ WorkerKeepAliveInline(w)
       \/ WorkerKeepAliveRequeue(w)
       \/ WorkerKeepAliveReactorAdd(w)
       \/ WorkerKeepAliveFinishOnShutdown(w)
       \/ WorkerKeepAliveClose(w)
       \/ WorkerEnsureReset(w)
  \/ ReactorPopInput
  \/ \E c \in Clients :
       \/ ReactorDeregister(c)
       \/ ReactorShutdownDrainToPool(c)
       \/ ReactorShutdownDrainClose(c)
  \/ ReactorWakeupToPool
  \/ ReactorWakeupClose
  \/ ReactorWakeupReregister
  \/ ReactorEnterShutdownDrain
  \/ ReactorFinishShutdown

Fairness ==
  /\ WF_vars(BeginReactorShutdown)
  /\ WF_vars(BeginPoolShutdown)
  /\ WF_vars(FinishPoolShutdown)
  /\ \A w \in Workers :
       /\ WF_vars(WorkerPop(w))
       /\ WF_vars(WorkerStartRequest(w))
       /\ WF_vars(WorkerFinishClose(w))
       /\ WF_vars(WorkerKeepAliveClose(w))
       /\ WF_vars(WorkerEnsureReset(w))
  /\ WF_vars(ReactorPopInput)
  /\ WF_vars(ReactorWakeupClose)
  /\ WF_vars(ReactorEnterShutdownDrain)
  /\ \A c \in Clients : WF_vars(ReactorShutdownDrainClose(c))
  /\ WF_vars(ReactorFinishShutdown)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---------------------------------------------------------------------------
\* Safety invariants
\* ---------------------------------------------------------------------------

\* Issue #4475 & 6.0.1 reactor race: no worker resets client.io_buffer while
\* another worker is actively buffering an HTTP response into it.
NoBufferCorruption ==
  \A c \in Clients : bufferState[c] # "corrupted"

\* Stronger ownership discipline: no worker mutates client.io_buffer in
\* process_client's ensure block after transferring ownership of the client.
NoPostHandoffReset ==
  ~requeueViolations

\* Reactor#wakeup! must not deregister a client's socket after handing the
\* client to ThreadPool and having a worker close that socket.
NoDeregisterAfterWorkerClose ==
  ~deregisterAfterClose

\* No thread pushes to @thread_pool after @thread_pool.shutdown sets @shutdown.
NoPushAfterPoolShutdown ==
  ~pushAfterShutdown

\* Every open client has a unique logical owner.
UniqueClientOwner ==
  \A c \in Clients :
    LET inPool == CountInSeq(poolQueue, c)
        inReactorIn == CountInSeq(reactorInput, c)
        inReactorReg == IF c \in reactorReg \/ (reactorPC = "waking_callback" /\ rclient = c)
                          THEN 1 ELSE 0
        workers == Cardinality(OwnersOf(c))
    IN /\ (clientState[c] = "open" => inPool + inReactorIn + inReactorReg + workers = 1)
       /\ (clientState[c] \in {"free", "closed", "async"} => inPool + inReactorIn + inReactorReg + workers = 0)

NoDoubleClose == ~doubleClose
NoUseAfterClose == ~useAfterClose

\* When shutdown completes, every accepted client has been closed (or hijacked).
NoClientLeakOnShutdown ==
  acceptPC = "done" => \A c \in Clients : clientState[c] \in {"free", "closed", "async"}

ShutdownCompletes ==
  (acceptPC = "stopping") ~> (acceptPC = "done")
=============================================================================
