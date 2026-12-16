----------------------------- MODULE ThreadPool -----------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS MinThreads, MaxThreadsValues, InitialMaxThreads, MaxIOThreads,
          AutoTrim, SpuriousWakeups

MaxMax == CHOOSE m \in MaxThreadsValues : \A k \in MaxThreadsValues : k <= m
Tid == 1..(MaxMax + MaxIOThreads + 1)

VARIABLES pc, io, todo, spawned, waiting, trimRequested, max, acceptLoop,
          probe, probePos
vars == <<pc, io, todo, spawned, waiting, trimRequested, max, acceptLoop,
          probe, probePos>>

Live == {t \in Tid : pc[t] # "none"}
Free == {t \in Tid : pc[t] = "none"}
Idle == {t \in Tid : pc[t] = "idle"}
NewId == CHOOSE t \in Free : TRUE

IOCount(iov) == Cardinality({t \in Live : iov[t]})
NormalCount(iov) == Cardinality({t \in Live : ~iov[t]})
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
  acceptLoop' = IF acceptLoop = "sleeping" THEN "checking" ELSE acceptLoop

WakeOneIdle(p) ==
  IF Idle = {} THEN pc' = p ELSE \E u \in Idle : pc' = [p EXCEPT ![u] = "woken"]

Init ==
  /\ pc = [t \in Tid |-> IF t <= MinThreads THEN "idle" ELSE "none"]
  /\ io = [t \in Tid |-> FALSE]
  /\ todo = 0
  /\ spawned = MinThreads
  /\ waiting = MinThreads
  /\ trimRequested = 0
  /\ max = InitialMaxThreads
  /\ acceptLoop = "checking"
  /\ probe = "none"
  /\ probePos = 0

TrimThread(t, iov, trv, wv) ==
  /\ pc' = [pc EXCEPT ![t] = "none"]
  /\ io' = [iov EXCEPT ![t] = FALSE]
  /\ spawned' = spawned - 1
  /\ trimRequested' = trv
  /\ waiting' = wv
  /\ SignalNotFull
  /\ UNCHANGED <<todo, max, probe, probePos>>

WaitForWork(t, iov, trv, wv) ==
  /\ pc' = [pc EXCEPT ![t] = "idle"]
  /\ io' = iov
  /\ trimRequested' = trv
  /\ waiting' = wv + 1
  /\ SignalNotFull
  /\ UNCHANGED <<todo, spawned, max, probe, probePos>>

TakeWork(t, iov, trv, wv, waited) ==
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
       ELSE UNCHANGED acceptLoop
  /\ UNCHANGED <<spawned, max>>

WorkLoop(t, iov, trv, wv, waited) ==
  IF todo = 0
    THEN IF trv > 0
           THEN IF spawned > MinThreads
                  THEN TrimThread(t, iov, trv - 1, wv)
                  ELSE WaitForWork(t, iov, 0, wv)
           ELSE IF spawned > MinThreads /\ OverMaxProcessors(iov)
                  THEN TrimThread(t, iov, trv, wv)
                  ELSE WaitForWork(t, iov, trv, wv)
    ELSE TakeWork(t, iov, trv, wv, waited)

TrimThreadIfRequested(t, iov) ==
  IF spawned <= MinThreads \/ spawned <= 1
    THEN WorkLoop(t, iov, trimRequested, waiting, FALSE)
    ELSE IF trimRequested > 0
      THEN TrimThread(t, iov, trimRequested - 1, waiting)
      ELSE IF OverMaxProcessors(iov)
        THEN TrimThread(t, iov, trimRequested, waiting)
        ELSE WorkLoop(t, iov, trimRequested, waiting, FALSE)

ThreadStarts(t) ==
  /\ pc[t] = "start"
  /\ WorkLoop(t, io, trimRequested, waiting, FALSE)

ThreadLoopTop(t) ==
  /\ pc[t] = "top"
  /\ IF io[t]
       THEN IF NormalCount(io) < max \/ (spawned = 1 /\ todo > 0)
              THEN TrimThreadIfRequested(t, [io EXCEPT ![t] = FALSE])
              ELSE TrimThread(t, io, trimRequested, waiting)
       ELSE TrimThreadIfRequested(t, io)

ThreadWakes(t) ==
  /\ pc[t] = "woken"
  /\ WorkLoop(t, io, trimRequested, waiting - 1, TRUE)

RequestFinishes(t) ==
  /\ pc[t] = "app"
  /\ pc' = [pc EXCEPT ![t] = "top"]
  /\ UNCHANGED <<io, todo, spawned, waiting, trimRequested, max, acceptLoop,
                 probe, probePos>>

MarkAsIOThread(t) ==
  /\ pc[t] = "app"
  /\ ~io[t]
  /\ io' = [io EXCEPT ![t] = TRUE]
  /\ pc' = [pc EXCEPT ![t] = "marking"]
  /\ UNCHANGED <<todo, spawned, waiting, trimRequested, max, acceptLoop,
                 probe, probePos>>

SpawnThreadIfNeeded(t) ==
  /\ pc[t] = "marking"
  /\ IF waiting < todo /\ CanSpawnProcessor
       THEN LET n == NewId
            IN /\ pc' = [pc EXCEPT ![t] = "app", ![n] = "start"]
               /\ io' = [io EXCEPT ![n] = FALSE]
               /\ spawned' = spawned + 1
       ELSE /\ pc' = [pc EXCEPT ![t] = "app"]
            /\ UNCHANGED <<io, spawned>>
  /\ SignalNotFull
  /\ UNCHANGED <<todo, waiting, trimRequested, max, probe, probePos>>

WaitUntilNotFull ==
  /\ acceptLoop = "checking"
  /\ acceptLoop' = IF GateOpen THEN "accepting" ELSE "sleeping"
  /\ UNCHANGED <<pc, io, todo, spawned, waiting, trimRequested, max, probe,
                 probePos>>

AcceptAndPush ==
  /\ acceptLoop = "accepting"
  /\ LET newTodo == todo + 1
         spawn == waiting < newTodo /\ CanSpawnProcessor
         n == NewId
         pc1 == IF spawn THEN [pc EXCEPT ![n] = "start"] ELSE pc
     IN /\ todo' = newTodo
        /\ spawned' = IF spawn THEN spawned + 1 ELSE spawned
        /\ io' = IF spawn THEN [io EXCEPT ![n] = FALSE] ELSE io
        /\ WakeOneIdle(pc1)
        /\ \/ UNCHANGED <<probe, probePos>>
           \/ probe = "none" /\ probe' = "queued" /\ probePos' = newTodo
  /\ acceptLoop' = "checking"
  /\ UNCHANGED <<waiting, trimRequested, max>>

Trim ==
  /\ AutoTrim
  /\ waiting - todo > 0
  /\ spawned - trimRequested > MinThreads
  /\ trimRequested' = trimRequested + 1
  /\ WakeOneIdle(pc)
  /\ UNCHANGED <<io, todo, spawned, waiting, max, acceptLoop, probe, probePos>>

UpdateMinMax(m) ==
  /\ m # max
  /\ max' = m
  /\ LET maxTrims == IF spawned > MinThreads THEN spawned - MinThreads ELSE 0
     IN trimRequested' = IF trimRequested > maxTrims THEN maxTrims
                                                    ELSE trimRequested
  /\ pc' = IF NormalProcessorsDelta(io, spawned, m) > 0
             THEN [t \in Tid |-> IF pc[t] = "idle" THEN "woken" ELSE pc[t]]
             ELSE pc
  /\ acceptLoop' = IF NotFull(m) /\ acceptLoop = "sleeping"
                     THEN "checking" ELSE acceptLoop
  /\ UNCHANGED <<io, todo, spawned, waiting, probe, probePos>>

SpuriousThreadWakeup(t) ==
  /\ SpuriousWakeups
  /\ pc[t] = "idle"
  /\ pc' = [pc EXCEPT ![t] = "woken"]
  /\ UNCHANGED <<io, todo, spawned, waiting, trimRequested, max, acceptLoop,
                 probe, probePos>>

SpuriousGateWakeup ==
  /\ SpuriousWakeups
  /\ acceptLoop = "sleeping"
  /\ acceptLoop' = "checking"
  /\ UNCHANGED <<pc, io, todo, spawned, waiting, trimRequested, max, probe,
                 probePos>>

Next ==
  \/ \E t \in Tid :
       \/ ThreadStarts(t)
       \/ ThreadLoopTop(t)
       \/ ThreadWakes(t)
       \/ RequestFinishes(t)
       \/ MarkAsIOThread(t)
       \/ SpawnThreadIfNeeded(t)
       \/ SpuriousThreadWakeup(t)
  \/ WaitUntilNotFull
  \/ AcceptAndPush
  \/ Trim
  \/ \E m \in MaxThreadsValues : UpdateMinMax(m)
  \/ SpuriousGateWakeup

Fairness ==
  /\ \A t \in Tid : /\ WF_vars(ThreadStarts(t))
                    /\ WF_vars(ThreadLoopTop(t))
                    /\ WF_vars(ThreadWakes(t))
                    /\ WF_vars(SpawnThreadIfNeeded(t))
  /\ WF_vars(WaitUntilNotFull)
  /\ WF_vars(AcceptAndPush)

Spec == Init /\ [][Next]_vars /\ Fairness

SpawnedCountsLiveThreads == spawned = Cardinality(Live)
WaitingCountsIdleThreads ==
  waiting = Cardinality({t \in Tid : pc[t] \in {"idle", "woken"}})
IdleThreadsAreNotIO ==
  \A t \in Tid : pc[t] \in {"idle", "woken", "none"} => ~io[t]
ThreadsWithinLimit == spawned <= MaxMax + MaxIOThreads
RequestsInFlight ==
  todo + Cardinality({t \in Tid : pc[t] \in {"app", "marking"}})
RequestsWithinLimit == RequestsInFlight <= MaxMax + MaxIOThreads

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
