----------------------------- MODULE ThreadPool -----------------------------
EXTENDS Naturals, FiniteSets, Sequences

(*
 * Bounded TLA+ model of Puma::ThreadPool (lib/puma/thread_pool.rb) and its
 * admission / producer interactions in Puma::Server (lib/puma/server.rb).
 *
 * Worker sets are modeled distinctly so death, reaping, and shutdown bugs
 * cannot be hidden by conflating them:
 *   - registered : members of @processors
 *   - Live       : threads that are actually alive (pc[t] \notin {"none", "dead"})
 *   - spawned    : the @spawned counter
 *
 * Feature flags (elements of Features):
 *   "Shutdown"      - graceful shutdown(timeout = -1)
 *   "ForceShutdown" - forced shutdown(timeout >= 0) with with_force_shutdown,
 *                     ForceShutdown raise, grace period, and Thread#kill
 *   "ResizeMin"     - update_min_max may change min as well as max
 *   "Death"         - unexpected worker thread death (idle, app, or IO-marked)
 *   "Reap"          - ThreadPool#reap discovering dead registered workers
 *   "ForceTrim"     - ThreadPool#trim(true) while workers are busy
 *   "OOB"           - out-of-band hooks (trigger_out_of_band_hook & waiter)
 *   "InitStartup"   - ThreadPool#initialize spawning MinThreads sequentially
 *   "MultiProducer" - reactor push and keep-alive worker requeueing
 *
 * Fairness / liveness assumptions:
 *   - Spec               : weak fairness on pool internal scheduling, wakeups,
 *                          startup, OOB completion, ForceShutdown unwinding,
 *                          shutdown return, and accept loop progress.
 *   - TerminatingSpec    : Spec + application work eventually finishes.
 *   - ReapingSpec        : TerminatingSpec + auto_reap eventually runs.
 *   - ForcedShutdownSpec : Spec + shutdown timeout and grace timeout eventually
 *                          fire (does NOT assume application work terminates).
 *)

CONSTANTS MinThreads, MaxThreadsValues, InitialMaxThreads, MaxIOThreads,
          AutoTrim, SpuriousWakeups, Features, WorkLimit

MaxMax == CHOOSE m \in MaxThreadsValues : \A k \in MaxThreadsValues : k <= m
Tid == 1..(MaxMax + MaxIOThreads + 1)

VARIABLES pc, registered, io, todo, spawned, waiting, trimRequested,
          min, max, acceptLoop, probe, probePos, phase, joining,
          initState, forceState, oob, jobs

vars == <<pc, registered, io, todo, spawned, waiting, trimRequested,
          min, max, acceptLoop, probe, probePos, phase, joining,
          initState, forceState, oob, jobs>>

Running == phase = "open"
ShuttingDown == phase \in {"joining", "forcing", "returned"}

Live == {t \in Tid : pc[t] \notin {"none", "dead"}}
Dead == {t \in Tid : pc[t] = "dead"}
Free == {t \in Tid : pc[t] = "none"}
Idle == {t \in Tid : pc[t] = "idle"}
Processing == {t \in Tid : pc[t] \in {"app", "marking"}}
NewId == CHOOSE t \in Free : TRUE

IOCount(iov) == Cardinality({t \in registered : iov[t]})
NormalCount(iov) == Cardinality({t \in registered : ~iov[t]})
NormalProcessorsDelta(iov, sp, mx) ==
  LET c == IOCount(iov)
      extra == IF c > MaxIOThreads THEN c - MaxIOThreads ELSE 0
  IN (sp - c) - (mx - extra)
CanSpawnProcessor == NormalProcessorsDelta(io, spawned, max) < 0
OverMaxProcessors(iov) == NormalProcessorsDelta(iov, spawned, max) > 0

BusyThreads == spawned - waiting + todo
IOAllowance == IF IOCount(io) < MaxIOThreads THEN IOCount(io) ELSE MaxIOThreads
NotFull(mx) == BusyThreads < mx + IOAllowance
GateOpen == NotFull(max)

SignalNotFull ==
  /\ acceptLoop' = IF acceptLoop = "sleeping" THEN "checking" ELSE acceptLoop
  /\ IF phase = "init" /\ initState.state = "waiting"
       THEN IF initState.remaining = 0
              THEN /\ phase' = "open"
                   /\ initState' = [remaining |-> 0, state |-> "done"]
              ELSE /\ phase' = "init"
                   /\ initState' = [initState EXCEPT !.state = "spawning"]
       ELSE UNCHANGED <<phase, initState>>

WakeOneIdle(p) ==
  IF Idle = {} THEN pc' = p ELSE \E u \in Idle : pc' = [p EXCEPT ![u] = "woken"]

EmptyJobs == [accepted |-> 0, queue |-> <<>>, started |-> <<>>,
              owner |-> [t \in Tid |-> 0], done |-> {}, lost |-> {}]

DefaultForceState ==
  [interruptible |-> [t \in Tid |-> FALSE], raised |-> [t \in Tid |-> FALSE]]

DefaultOOB == [pending |-> FALSE, running |-> FALSE]

Enqueue ==
  IF WorkLimit = 0 THEN UNCHANGED jobs
  ELSE jobs' = [jobs EXCEPT !.accepted = @ + 1,
                            !.queue = Append(@, jobs.accepted + 1)]

Dispatch(t) ==
  IF WorkLimit = 0 THEN UNCHANGED jobs
  ELSE jobs' = [jobs EXCEPT !.queue = Tail(@),
                            !.started = Append(@, Head(jobs.queue)),
                            !.owner[t] = Head(jobs.queue)]

Complete(t) ==
  IF WorkLimit = 0 THEN UNCHANGED jobs
  ELSE jobs' = [jobs EXCEPT !.done = @ \cup {jobs.owner[t]}, !.owner[t] = 0]

Abandon(t) ==
  IF WorkLimit = 0 THEN UNCHANGED jobs
  ELSE jobs' = [jobs EXCEPT !.lost = @ \cup {jobs.owner[t]}, !.owner[t] = 0]

AbandonSet(S) ==
  IF WorkLimit = 0 \/ S = {} THEN UNCHANGED jobs
  ELSE jobs' = [jobs EXCEPT
                  !.lost = @ \cup {jobs.owner[t] : t \in S},
                  !.owner = [t \in Tid |-> IF t \in S THEN 0 ELSE @[t]]]

StartInit == "InitStartup" \in Features /\ MinThreads > 0

Init ==
  /\ min = MinThreads
  /\ max = InitialMaxThreads
  /\ phase = IF StartInit THEN "init" ELSE "open"
  /\ initState = IF StartInit
                   THEN [remaining |-> MinThreads, state |-> "spawning"]
                   ELSE [remaining |-> 0, state |-> "done"]
  /\ joining = {}
  /\ forceState = DefaultForceState
  /\ oob = DefaultOOB
  /\ jobs = EmptyJobs
  /\ pc = [t \in Tid |-> IF ~StartInit /\ t <= MinThreads THEN "idle" ELSE "none"]
  /\ registered = IF StartInit THEN {} ELSE {t \in Tid : t <= MinThreads}
  /\ io = [t \in Tid |-> FALSE]
  /\ todo = 0
  /\ spawned = IF StartInit THEN 0 ELSE MinThreads
  /\ waiting = IF StartInit THEN 0 ELSE MinThreads
  /\ trimRequested = 0
  /\ acceptLoop = "checking"
  /\ probe = "none"
  /\ probePos = 0

\* ThreadPool#initialize: spawn one worker at a time and wait on @not_full.
InitSpawn ==
  /\ phase = "init"
  /\ initState.state = "spawning"
  /\ initState.remaining > 0
  /\ LET n == NewId
     IN /\ pc' = [pc EXCEPT ![n] = "start"]
        /\ registered' = registered \cup {n}
        /\ io' = [io EXCEPT ![n] = FALSE]
        /\ spawned' = spawned + 1
  /\ initState' = [remaining |-> initState.remaining - 1, state |-> "waiting"]
  /\ UNCHANGED <<todo, waiting, trimRequested, min, max, acceptLoop,
                 probe, probePos, phase, joining, forceState, oob, jobs>>

TrimThread(t, iov, trv, wv) ==
  /\ joining' = joining \ {t}
  /\ pc' = [pc EXCEPT ![t] = "none"]
  /\ registered' = registered \ {t}
  /\ io' = [iov EXCEPT ![t] = FALSE]
  /\ spawned' = spawned - 1
  /\ trimRequested' = trv
  /\ waiting' = wv
  /\ SignalNotFull
  /\ UNCHANGED <<todo, min, max, probe, probePos, forceState, oob, jobs>>

WaitForWork(t, iov, trv, wv) ==
  /\ IF "OOB" \in Features /\ oob.pending /\ spawned = wv + 1
       THEN /\ pc' = [pc EXCEPT ![t] = "oob"]
            /\ oob' = [oob EXCEPT !.running = TRUE]
            /\ UNCHANGED <<acceptLoop, phase, initState>>
       ELSE /\ pc' = [pc EXCEPT ![t] = "idle"]
            /\ UNCHANGED oob
            /\ SignalNotFull
  /\ io' = iov
  /\ trimRequested' = trv
  /\ waiting' = wv + 1
  /\ UNCHANGED <<registered, todo, spawned, min, max, probe, probePos,
                 joining, forceState, jobs>>

FinishOOBHook(t) ==
  /\ pc[t] = "oob"
  /\ pc' = [pc EXCEPT ![t] = "idle"]
  /\ oob' = [pending |-> FALSE, running |-> FALSE]
  /\ acceptLoop' = IF acceptLoop \in {"oob_wait", "sleeping"}
                     THEN "checking" ELSE acceptLoop
  /\ IF phase = "init" /\ initState.state = "waiting"
       THEN IF initState.remaining = 0
              THEN /\ phase' = "open"
                   /\ initState' = [remaining |-> 0, state |-> "done"]
              ELSE /\ phase' = "init"
                   /\ initState' = [initState EXCEPT !.state = "spawning"]
       ELSE UNCHANGED <<phase, initState>>
  /\ UNCHANGED <<registered, io, todo, spawned, waiting, trimRequested,
                 min, max, probe, probePos, joining, forceState, jobs>>

WaitWhileOOB ==
  /\ "OOB" \in Features
  /\ Running
  /\ oob.running
  /\ acceptLoop = "checking"
  /\ acceptLoop' = "oob_wait"
  /\ UNCHANGED <<pc, registered, io, todo, spawned, waiting, trimRequested,
                 min, max, probe, probePos, phase, joining, initState,
                 forceState, oob, jobs>>

TakeWork(t, iov, trv, wv, waited) ==
  /\ Dispatch(t)
  /\ pc' = [pc EXCEPT ![t] = "app"]
  /\ todo' = todo - 1
  /\ io' = iov
  /\ trimRequested' = trv
  /\ waiting' = wv
  /\ IF probe = "queued"
       THEN /\ probePos' = probePos - 1
            /\ probe' = IF probePos = 1 THEN "started" ELSE "queued"
       ELSE UNCHANGED <<probe, probePos>>
  /\ IF ~waited /\ (spawned - wv + (todo - 1)) < max + (IF IOCount(iov) < MaxIOThreads THEN IOCount(iov) ELSE MaxIOThreads)
       THEN SignalNotFull
       ELSE UNCHANGED <<acceptLoop, phase, initState>>
  /\ UNCHANGED <<registered, spawned, min, max, joining, forceState, oob>>

WorkLoop(t, iov, trv, wv, waited) ==
  IF todo = 0
    THEN IF trv > 0
           THEN IF ShuttingDown \/ spawned > min
                  THEN TrimThread(t, iov, trv - 1, wv)
                  ELSE WaitForWork(t, iov, 0, wv)
           ELSE IF ~ShuttingDown /\ spawned > min /\ OverMaxProcessors(iov)
                  THEN TrimThread(t, iov, trv, wv)
                  ELSE WaitForWork(t, iov, trv, wv)
    ELSE TakeWork(t, iov, trv, wv, waited)

TrimThreadIfRequested(t, iov) ==
  IF ShuttingDown \/ spawned <= min \/ spawned <= 1
    THEN WorkLoop(t, iov, trimRequested, waiting, FALSE)
    ELSE IF trimRequested > 0
      THEN TrimThread(t, iov, trimRequested - 1, waiting)
      ELSE IF OverMaxProcessors(iov)
        THEN TrimThread(t, iov, trimRequested, waiting)
        ELSE WorkLoop(t, iov, trimRequested, waiting, FALSE)

ThreadStarts(t) ==
  /\ ~oob.running
  /\ pc[t] = "start"
  /\ WorkLoop(t, io, trimRequested, waiting, FALSE)

ThreadLoopTop(t) ==
  /\ ~oob.running
  /\ pc[t] = "top"
  /\ IF io[t]
       THEN IF NormalCount(io) < max \/ (spawned = 1 /\ todo > 0)
              THEN TrimThreadIfRequested(t, [io EXCEPT ![t] = FALSE])
              ELSE TrimThread(t, io, trimRequested, waiting)
       ELSE TrimThreadIfRequested(t, io)

ThreadWakes(t) ==
  /\ ~oob.running
  /\ pc[t] = "woken"
  /\ WorkLoop(t, io, trimRequested, waiting - 1, TRUE)

RequestFinishes(t) ==
  /\ pc[t] = "app"
  /\ ~forceState.raised[t]
  /\ ~forceState.interruptible[t]
  /\ Complete(t)
  /\ pc' = [pc EXCEPT ![t] = "top"]
  /\ IF "OOB" \in Features
       THEN \/ UNCHANGED oob
            \/ oob' = [oob EXCEPT !.pending = TRUE]
       ELSE UNCHANGED oob
  /\ UNCHANGED <<registered, io, todo, spawned, waiting, trimRequested,
                 min, max, acceptLoop, probe, probePos, phase, joining,
                 initState, forceState>>

MarkAsIOThread(t) ==
  /\ pc[t] = "app"
  /\ ~forceState.raised[t]
  /\ ~io[t]
  /\ io' = [io EXCEPT ![t] = TRUE]
  /\ pc' = [pc EXCEPT ![t] = "marking"]
  /\ UNCHANGED <<registered, todo, spawned, waiting, trimRequested,
                 min, max, acceptLoop, probe, probePos, phase, joining,
                 initState, forceState, oob, jobs>>

SpawnThreadIfNeeded(t) ==
  /\ ~oob.running
  /\ pc[t] = "marking"
  /\ IF Running /\ waiting < todo /\ CanSpawnProcessor
       THEN LET n == NewId
            IN /\ pc' = [pc EXCEPT ![t] = "app", ![n] = "start"]
               /\ registered' = registered \cup {n}
               /\ io' = [io EXCEPT ![n] = FALSE]
               /\ spawned' = spawned + 1
       ELSE /\ pc' = [pc EXCEPT ![t] = "app"]
            /\ UNCHANGED <<registered, io, spawned>>
  /\ IF Running THEN SignalNotFull ELSE UNCHANGED <<acceptLoop, phase, initState>>
  /\ UNCHANGED <<todo, waiting, trimRequested, min, max, probe, probePos,
                 joining, forceState, oob, jobs>>

WaitUntilNotFull ==
  /\ Running
  /\ ~oob.running
  /\ acceptLoop = "checking"
  /\ acceptLoop' = IF GateOpen THEN "accepting" ELSE "sleeping"
  /\ UNCHANGED <<pc, registered, io, todo, spawned, waiting, trimRequested,
                 min, max, probe, probePos, phase, joining, initState,
                 forceState, oob, jobs>>

PushWork(pcBase) ==
  LET newTodo == todo + 1
      spawn == waiting < newTodo /\ CanSpawnProcessor
      n == NewId
      pc1 == IF spawn THEN [pcBase EXCEPT ![n] = "start"] ELSE pcBase
  IN /\ todo' = newTodo
     /\ spawned' = IF spawn THEN spawned + 1 ELSE spawned
     /\ registered' = IF spawn THEN registered \cup {n} ELSE registered
     /\ io' = IF spawn THEN [io EXCEPT ![n] = FALSE] ELSE io
     /\ WakeOneIdle(pc1)
     /\ \/ UNCHANGED <<probe, probePos>>
        \/ probe = "none" /\ probe' = "queued" /\ probePos' = newTodo

AcceptAndPush ==
  /\ Running
  /\ ~oob.running
  /\ acceptLoop = "accepting"
  /\ WorkLimit = 0 \/ jobs.accepted < WorkLimit
  /\ Enqueue
  /\ PushWork(pc)
  /\ acceptLoop' = "checking"
  /\ UNCHANGED <<waiting, trimRequested, min, max, phase, joining,
                 initState, forceState, oob>>

\* Reactor thread pushing buffered clients directly into ThreadPool#<<.
ReactorPush ==
  /\ "MultiProducer" \in Features
  /\ Running
  /\ ~oob.running
  /\ WorkLimit = 0 \/ jobs.accepted < WorkLimit
  /\ Enqueue
  /\ PushWork(pc)
  /\ UNCHANGED <<waiting, trimRequested, min, max, acceptLoop, phase, joining,
                 initState, forceState, oob>>

\* Worker in process_client requeueing a ready keep-alive client.
\* Note: `@thread_pool.waiting > 0` is read without @mutex, so waiting may be
\* non-zero by the time `@thread_pool.with_mutex` is acquired.
KeepAliveRequeue(t) ==
  /\ "MultiProducer" \in Features
  /\ Running
  /\ ~oob.running
  /\ pc[t] = "app"
  /\ ~forceState.raised[t]
  /\ ~forceState.interruptible[t]
  /\ WorkLimit = 0 \/ jobs.accepted < WorkLimit
  /\ IF WorkLimit = 0
       THEN UNCHANGED jobs
       ELSE jobs' = [jobs EXCEPT
                       !.done = @ \cup {jobs.owner[t]},
                       !.owner[t] = 0,
                       !.accepted = @ + 1,
                       !.queue = Append(@, jobs.accepted + 1)]
  /\ PushWork([pc EXCEPT ![t] = "top"])
  /\ UNCHANGED <<waiting, trimRequested, min, max, acceptLoop, phase, joining,
                 initState, forceState, oob>>

Trim ==
  /\ Running
  /\ ~oob.running
  /\ AutoTrim
  /\ waiting - todo > 0
  /\ spawned - trimRequested > min
  /\ trimRequested' = trimRequested + 1
  /\ WakeOneIdle(pc)
  /\ UNCHANGED <<registered, io, todo, spawned, waiting, min, max, acceptLoop,
                 probe, probePos, phase, joining, initState, forceState,
                 oob, jobs>>

ForceTrim ==
  /\ "ForceTrim" \in Features
  /\ Running
  /\ ~oob.running
  /\ spawned - trimRequested > min
  /\ trimRequested' = trimRequested + 1
  /\ WakeOneIdle(pc)
  /\ UNCHANGED <<registered, io, todo, spawned, waiting, min, max, acceptLoop,
                 probe, probePos, phase, joining, initState, forceState,
                 oob, jobs>>

UpdateMinMax(lo, m) ==
  /\ phase # "init"
  /\ ~oob.running
  /\ lo <= m
  /\ lo # min \/ m # max
  /\ min' = lo
  /\ max' = m
  /\ LET maxTrims == IF spawned > lo THEN spawned - lo ELSE 0
         tr1 == IF Running /\ trimRequested > maxTrims THEN maxTrims ELSE trimRequested
         \* Spawn and registration are atomic here. In Ruby, a start hook
         \* can resize the pool between these steps.
         spawn == Running /\ spawned = Cardinality(registered)
                          /\ waiting < todo /\ NormalProcessorsDelta(io, spawned, m) < 0
         n == NewId
         sp1 == IF spawn THEN spawned + 1 ELSE spawned
         reg1 == IF spawn THEN registered \cup {n} ELSE registered
         io1 == IF spawn THEN [io EXCEPT ![n] = FALSE] ELSE io
         pc1 == IF spawn THEN [pc EXCEPT ![n] = "start"] ELSE pc
         c1 == Cardinality({t \in reg1 : io1[t]})
         extra1 == IF c1 > MaxIOThreads THEN c1 - MaxIOThreads ELSE 0
         overMax == (sp1 - c1) - (m - extra1) > 0
         ioAllow1 == IF c1 < MaxIOThreads THEN c1 ELSE MaxIOThreads
         notFull1 == (sp1 - waiting + todo) < m + ioAllow1
     IN /\ trimRequested' = tr1
        /\ spawned' = sp1
        /\ registered' = reg1
        /\ io' = io1
        /\ pc' = IF Running /\ overMax
                   THEN [t \in Tid |-> IF pc1[t] = "idle" THEN "woken" ELSE pc1[t]]
                   ELSE pc1
        /\ acceptLoop' = IF Running /\ notFull1 /\ acceptLoop = "sleeping"
                           THEN "checking" ELSE acceptLoop
  /\ UNCHANGED <<todo, waiting, probe, probePos, phase, joining,
                 initState, forceState, oob, jobs>>

\* Unexpected worker death (idle, processing, or IO-marked).
\* Dead thread remains in @processors and @spawned until reap or shutdown.
ThreadDies(t) ==
  /\ "Death" \in Features
  /\ ~oob.running
  /\ pc[t] \in {"idle", "woken", "app", "marking"}
  /\ pc' = [pc EXCEPT ![t] = "dead"]
  /\ waiting' = IF pc[t] \in {"idle", "woken"} THEN waiting - 1 ELSE waiting
  /\ joining' = joining \ {t}
  /\ forceState' = IF "ForceShutdown" \in Features
                     THEN [interruptible |-> [forceState.interruptible EXCEPT ![t] = FALSE],
                           raised |-> [forceState.raised EXCEPT ![t] = FALSE]]
                     ELSE forceState
  /\ IF pc[t] \in {"app", "marking"} THEN Abandon(t) ELSE UNCHANGED jobs
  /\ UNCHANGED <<registered, io, todo, spawned, trimRequested, min, max,
                 acceptLoop, probe, probePos, phase, initState, oob>>

\* ThreadPool#reap: remove dead threads from @processors and decrement @spawned.
Reap ==
  /\ "Reap" \in Features
  /\ Running
  /\ ~oob.running
  /\ (registered \cap Dead) # {}
  /\ LET dead == registered \cap Dead
         reg1 == registered \ dead
         sp1 == spawned - Cardinality(dead)
         pc1 == [t \in Tid |-> IF t \in dead THEN "none" ELSE pc[t]]
         io1 == [t \in Tid |-> IF t \in dead THEN FALSE ELSE io[t]]
         c1 == Cardinality({t \in reg1 : io1[t]})
         extra1 == IF c1 > MaxIOThreads THEN c1 - MaxIOThreads ELSE 0
         canSpawn == (sp1 - c1) - (max - extra1) < 0
         spawn == waiting < todo /\ canSpawn
         n == CHOOSE t \in {u \in Tid : pc1[u] = "none"} : TRUE
     IN /\ registered' = IF spawn THEN reg1 \cup {n} ELSE reg1
        /\ spawned' = IF spawn THEN sp1 + 1 ELSE sp1
        /\ pc' = IF spawn THEN [pc1 EXCEPT ![n] = "start"] ELSE pc1
        /\ io' = IF spawn THEN [io1 EXCEPT ![n] = FALSE] ELSE io1
  /\ SignalNotFull
  /\ UNCHANGED <<todo, waiting, trimRequested, min, max,
                 probe, probePos, joining, forceState, oob, jobs>>

\* ThreadPool#with_force_shutdown entry and exit.
EnterForceShutdown(t) ==
  /\ "ForceShutdown" \in Features
  /\ pc[t] = "app"
  /\ ~forceState.interruptible[t]
  /\ ~forceState.raised[t]
  /\ IF phase = "forcing"
       THEN /\ pc' = [pc EXCEPT ![t] = "top"]
            /\ Abandon(t)
            /\ UNCHANGED forceState
       ELSE /\ forceState' = [forceState EXCEPT !.interruptible[t] = TRUE]
            /\ UNCHANGED <<pc, jobs>>
  /\ UNCHANGED <<registered, io, todo, spawned, waiting, trimRequested,
                 min, max, acceptLoop, probe, probePos, phase, joining,
                 initState, oob>>

ExitForceShutdown(t) ==
  /\ "ForceShutdown" \in Features
  /\ pc[t] = "app"
  /\ forceState.interruptible[t]
  /\ ~forceState.raised[t]
  /\ forceState' = [forceState EXCEPT !.interruptible[t] = FALSE]
  /\ UNCHANGED <<pc, registered, io, todo, spawned, waiting, trimRequested,
                 min, max, acceptLoop, probe, probePos, phase, joining,
                 initState, oob, jobs>>

ForceShutdownRaised(t) ==
  /\ "ForceShutdown" \in Features
  /\ pc[t] = "app"
  /\ forceState.raised[t]
  /\ pc' = [pc EXCEPT ![t] = "top"]
  /\ forceState' = [interruptible |-> [forceState.interruptible EXCEPT ![t] = FALSE],
                    raised |-> [forceState.raised EXCEPT ![t] = FALSE]]
  /\ Abandon(t)
  /\ UNCHANGED <<registered, io, todo, spawned, waiting, trimRequested,
                 min, max, acceptLoop, probe, probePos, phase, joining,
                 initState, oob>>

BeginShutdown ==
  /\ ("Shutdown" \in Features \/ "ForceShutdown" \in Features)
  /\ Running
  /\ ~oob.running
  /\ phase' = "joining"
  /\ joining' = registered \cap Live
  /\ trimRequested' = spawned
  /\ pc' = [t \in Tid |-> IF pc[t] = "idle" THEN "woken" ELSE pc[t]]
  /\ acceptLoop' = "closed"
  /\ UNCHANGED <<registered, io, todo, spawned, waiting, min, max,
                 probe, probePos, initState, forceState, oob, jobs>>

\* Forced shutdown: initial timeout expired, raise ForceShutdown in interruptible threads.
ShutdownTimeout ==
  /\ "ForceShutdown" \in Features
  /\ phase = "joining"
  /\ joining # {}
  /\ phase' = "forcing"
  /\ forceState' = [forceState EXCEPT
                      !.raised = [t \in Tid |->
                        IF t \in joining /\ forceState.interruptible[t]
                          THEN TRUE ELSE forceState.raised[t]]]
  /\ UNCHANGED <<pc, registered, io, todo, spawned, waiting, trimRequested,
                 min, max, acceptLoop, probe, probePos, joining, initState,
                 oob, jobs>>

\* Forced shutdown: grace period expired, Thread#kill remaining joined threads.
ShutdownGraceTimeout ==
  /\ "ForceShutdown" \in Features
  /\ phase = "forcing"
  /\ joining # {}
  /\ LET killed == joining \cap Live
         killedWaiting == killed \cap {t \in Tid : pc[t] \in {"idle", "woken", "oob"}}
         killedBusy == killed \cap Processing
     IN /\ pc' = [t \in Tid |-> IF t \in killed THEN "dead" ELSE pc[t]]
        /\ waiting' = waiting - Cardinality(killedWaiting)
        /\ joining' = {}
        /\ forceState' = [interruptible |-> [t \in Tid |-> IF t \in killed THEN FALSE ELSE forceState.interruptible[t]],
                          raised |-> [t \in Tid |-> IF t \in killed THEN FALSE ELSE forceState.raised[t]]]
        /\ oob' = IF \E t \in killed : pc[t] = "oob"
                    THEN [oob EXCEPT !.running = FALSE] ELSE oob
        /\ AbandonSet(killedBusy)
  /\ UNCHANGED <<registered, io, todo, spawned, trimRequested, min, max,
                 acceptLoop, probe, probePos, phase, initState>>

ReturnFromShutdown ==
  /\ phase \in {"joining", "forcing"}
  /\ joining = {}
  /\ ~oob.running
  /\ phase' = "returned"
  /\ spawned' = 0
  /\ registered' = {}
  /\ pc' = [t \in Tid |-> IF pc[t] = "dead" THEN "none" ELSE pc[t]]
  /\ io' = [t \in Tid |-> IF pc[t] = "dead" THEN FALSE ELSE io[t]]
  /\ UNCHANGED <<todo, waiting, trimRequested, min, max, acceptLoop,
                 probe, probePos, joining, initState, forceState, oob, jobs>>

SpuriousThreadWakeup(t) ==
  /\ SpuriousWakeups
  /\ ~oob.running
  /\ pc[t] = "idle"
  /\ pc' = [pc EXCEPT ![t] = "woken"]
  /\ UNCHANGED <<registered, io, todo, spawned, waiting, trimRequested,
                 min, max, acceptLoop, probe, probePos, phase, joining,
                 initState, forceState, oob, jobs>>

SpuriousGateWakeup ==
  /\ SpuriousWakeups
  /\ Running
  /\ ~oob.running
  /\ acceptLoop = "sleeping"
  /\ acceptLoop' = "checking"
  /\ UNCHANGED <<pc, registered, io, todo, spawned, waiting, trimRequested,
                 min, max, probe, probePos, phase, joining, initState,
                 forceState, oob, jobs>>

Minimums(m) == IF "ResizeMin" \in Features THEN 0..m ELSE {MinThreads}

Next ==
  \/ InitSpawn
  \/ BeginShutdown
  \/ ShutdownTimeout
  \/ ShutdownGraceTimeout
  \/ ReturnFromShutdown
  \/ WaitWhileOOB
  \/ \E t \in Tid :
       \/ ThreadStarts(t)
       \/ ThreadLoopTop(t)
       \/ ThreadWakes(t)
       \/ RequestFinishes(t)
       \/ MarkAsIOThread(t)
       \/ SpawnThreadIfNeeded(t)
       \/ FinishOOBHook(t)
       \/ KeepAliveRequeue(t)
       \/ ThreadDies(t)
       \/ EnterForceShutdown(t)
       \/ ExitForceShutdown(t)
       \/ ForceShutdownRaised(t)
       \/ SpuriousThreadWakeup(t)
  \/ WaitUntilNotFull
  \/ AcceptAndPush
  \/ ReactorPush
  \/ Trim
  \/ ForceTrim
  \/ Reap
  \/ \E m \in MaxThreadsValues : \E lo \in Minimums(m) : UpdateMinMax(lo, m)
  \/ SpuriousGateWakeup

Fairness ==
  /\ \A t \in Tid : /\ WF_vars(ThreadStarts(t))
                    /\ WF_vars(ThreadLoopTop(t))
                    /\ WF_vars(ThreadWakes(t))
                    /\ WF_vars(SpawnThreadIfNeeded(t))
                    /\ WF_vars(FinishOOBHook(t))
                    /\ WF_vars(ForceShutdownRaised(t))
  /\ WF_vars(InitSpawn)
  /\ WF_vars(ReturnFromShutdown)
  /\ WF_vars(WaitUntilNotFull)
  /\ WF_vars(AcceptAndPush)

Spec == Init /\ [][Next]_vars /\ Fairness

TerminatingSpec == Spec /\ \A t \in Tid : WF_vars(RequestFinishes(t))

ReapingSpec == TerminatingSpec /\ WF_vars(Reap)

ForcedShutdownSpec == Spec /\ WF_vars(ShutdownTimeout) /\ WF_vars(ShutdownGraceTimeout)

\* ---------------------------------------------------------------------------
\* Safety invariants
\* ---------------------------------------------------------------------------

SpawnedCountsLiveThreads == spawned = Cardinality(Live)
WaitingCountsIdleThreads ==
  waiting = Cardinality({t \in Tid : pc[t] \in {"idle", "woken", "oob"}})
IdleThreadsAreNotIO ==
  \A t \in Tid : pc[t] \in {"idle", "woken", "oob", "none"} => ~io[t]
ThreadsWithinLimit == spawned <= MaxMax + MaxIOThreads
RequestsInFlight == todo + Cardinality(Processing)
RequestsWithinLimit == RequestsInFlight <= MaxMax + MaxIOThreads

Accounting ==
  /\ spawned = Cardinality(registered)
  /\ WaitingCountsIdleThreads
  /\ IdleThreadsAreNotIO
  /\ ThreadsWithinLimit
  /\ (Running => Live \subseteq registered)

InQueue == {jobs.queue[i] : i \in DOMAIN jobs.queue}
InService == {jobs.owner[t] : t \in Processing}
WorkConserved ==
  /\ todo = Len(jobs.queue)
  /\ \A t \in Tid : (jobs.owner[t] # 0) = (t \in Processing)
  /\ InQueue \cup InService \cup jobs.done \cup jobs.lost = 1..jobs.accepted
  /\ todo + Cardinality(Processing) + Cardinality(jobs.done)
          + Cardinality(jobs.lost) = jobs.accepted

AtMostOnce ==
  /\ \A i, j \in DOMAIN jobs.started : i # j => jobs.started[i] # jobs.started[j]
  /\ jobs.done \cap jobs.lost = {}

DispatchOnceInOrder ==
  /\ AtMostOnce
  /\ Len(jobs.started) + todo = jobs.accepted
  /\ \A i \in DOMAIN jobs.started : jobs.started[i] = i

BacklogHasWorker == Running /\ max > 0 /\ todo > 0 => Live # {}
ShutdownCoversWorkers == ShuttingDown => Live \subseteq joining
GracefulReturnDrained == phase = "returned" => Live = {} /\ todo = 0
ForcedReturnNoLiveWorkers == phase = "returned" => Live = {}
OOBExclusive == oob.running => Processing = {} /\ todo = 0

\* ---------------------------------------------------------------------------
\* Action & temporal properties
\* ---------------------------------------------------------------------------

ShutdownNoNewWork ==
  [][ShuttingDown => jobs'.accepted = jobs.accepted]_vars

ShutdownNoNewWorkers ==
  [][ShuttingDown => Live' \subseteq Live]_vars

ShutdownCompletes == (phase \in {"joining", "forcing"}) ~> (phase = "returned")
AllWorkStarts == (todo > 0) ~> (todo = 0)
ResizeConverges ==
  \A m \in MaxThreadsValues : (max = m /\ spawned > m) ~> (max # m \/ spawned <= m)

InitCompletes == (phase = "init") ~> (phase = "open")
OOBCompletes == oob.running ~> ~oob.running
OOBWaiterWakes == (acceptLoop = "oob_wait") ~> (acceptLoop # "oob_wait")
DeadThreadsReaped ==
  (Running /\ (registered \cap Dead) # {}) ~> (~Running \/ (registered \cap Dead) = {})
RecoveryRestoresProgress ==
  (Running /\ todo > 0) ~> (~Running \/ todo = 0)

AcceptLoopWakesWithRoom ==
  [](acceptLoop = "sleeping" /\ BusyThreads < max
       => <>(acceptLoop # "sleeping" \/ BusyThreads >= max))
AcceptLoopAdmitsIOThreads ==
  [](acceptLoop = "sleeping" /\ BusyThreads < max + IOAllowance
       => <>(acceptLoop # "sleeping" \/ BusyThreads >= max + IOAllowance))
QueuedRequestStarts == (probe = "queued") ~> (probe = "started")

\* Check the resize transition itself, not an unrelated missed signal or a
\* subsequent request completion that happens to wake the accept loop.
ResizeSignalsNewRoom ==
  [][(acceptLoop = "sleeping" /\ ~GateOpen /\ max' > max /\ GateOpen'
      /\ \A t \in Live : pc[t] = "app")
      => acceptLoop' # "sleeping"]_vars

\* With queue_requests on, admission does not wait for a worker. Check drain
\* with two backlog slots and no submissions after the shrink to zero.
QueueRequestsOn == TRUE
ShrinkWithBacklog ==
  /\ (max' # max => (max' < max /\ todo > 0))
  /\ todo' <= 2
  /\ (max = 0 => todo' <= todo)

\* A worker can retire while there is queued work, but not the last worker.
RetirementPreservesBacklog ==
  [][(spawned > 0 /\ todo > 0) => spawned' > 0]_vars
=============================================================================
