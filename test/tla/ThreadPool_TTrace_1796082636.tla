---- MODULE ThreadPool_TTrace_1796082636 ----
EXTENDS Sequences, TLCExt, Toolbox, ThreadPool, Naturals, TLC

_expression ==
    LET ThreadPool_TEExpression == INSTANCE ThreadPool_TEExpression
    IN ThreadPool_TEExpression!expression
----

_trace ==
    LET ThreadPool_TETrace == INSTANCE ThreadPool_TETrace
    IN ThreadPool_TETrace!trace
----

_prop ==
    ~<>[](
        todo = (1)
        /\
        spawned = (1)
        /\
        pc = (<<"none", "app", "none">>)
        /\
        waiting = (0)
        /\
        max = (2)
        /\
        io = (<<FALSE, TRUE, FALSE>>)
        /\
        acceptLoop = ("sleeping")
        /\
        trimRequested = (0)
        /\
        probePos = (1)
        /\
        probe = ("queued")
    )
----

_init ==
    /\ probePos = _TETrace[1].probePos
    /\ pc = _TETrace[1].pc
    /\ probe = _TETrace[1].probe
    /\ max = _TETrace[1].max
    /\ todo = _TETrace[1].todo
    /\ spawned = _TETrace[1].spawned
    /\ waiting = _TETrace[1].waiting
    /\ io = _TETrace[1].io
    /\ acceptLoop = _TETrace[1].acceptLoop
    /\ trimRequested = _TETrace[1].trimRequested
----

_next ==
    /\ \E i,j \in DOMAIN _TETrace:
        /\ \/ /\ j = i + 1
              /\ i = TLCGet("level")
        /\ probePos  = _TETrace[i].probePos
        /\ probePos' = _TETrace[j].probePos
        /\ pc  = _TETrace[i].pc
        /\ pc' = _TETrace[j].pc
        /\ probe  = _TETrace[i].probe
        /\ probe' = _TETrace[j].probe
        /\ max  = _TETrace[i].max
        /\ max' = _TETrace[j].max
        /\ todo  = _TETrace[i].todo
        /\ todo' = _TETrace[j].todo
        /\ spawned  = _TETrace[i].spawned
        /\ spawned' = _TETrace[j].spawned
        /\ waiting  = _TETrace[i].waiting
        /\ waiting' = _TETrace[j].waiting
        /\ io  = _TETrace[i].io
        /\ io' = _TETrace[j].io
        /\ acceptLoop  = _TETrace[i].acceptLoop
        /\ acceptLoop' = _TETrace[j].acceptLoop
        /\ trimRequested  = _TETrace[i].trimRequested
        /\ trimRequested' = _TETrace[j].trimRequested

\* Uncomment the ASSUME below to write the states of the error trace
\* to the given file in Json format. Note that you can pass any tuple
\* to `JsonSerialize`. For example, a sub-sequence of _TETrace.
    \* ASSUME
    \*     LET J == INSTANCE Json
    \*         IN J!JsonSerialize("ThreadPool_TTrace_1796082636.json", _TETrace)

=============================================================================

 Note that you can extract this module `ThreadPool_TEExpression`
  to a dedicated file to reuse `expression` (the module in the 
  dedicated `ThreadPool_TEExpression.tla` file takes precedence 
  over the module `ThreadPool_TEExpression` below).

---- MODULE ThreadPool_TEExpression ----
EXTENDS Sequences, TLCExt, Toolbox, ThreadPool, Naturals, TLC

expression == 
    [
        \* To hide variables of the `ThreadPool` spec from the error trace,
        \* remove the variables below.  The trace will be written in the order
        \* of the fields of this record.
        probePos |-> probePos
        ,pc |-> pc
        ,probe |-> probe
        ,max |-> max
        ,todo |-> todo
        ,spawned |-> spawned
        ,waiting |-> waiting
        ,io |-> io
        ,acceptLoop |-> acceptLoop
        ,trimRequested |-> trimRequested
        
        \* Put additional constant-, state-, and action-level expressions here:
        \* ,_stateNumber |-> _TEPosition
        \* ,_probePosUnchanged |-> probePos = probePos'
        
        \* Format the `probePos` variable as Json value.
        \* ,_probePosJson |->
        \*     LET J == INSTANCE Json
        \*     IN J!ToJson(probePos)
        
        \* Lastly, you may build expressions over arbitrary sets of states by
        \* leveraging the _TETrace operator.  For example, this is how to
        \* count the number of times a spec variable changed up to the current
        \* state in the trace.
        \* ,_probePosModCount |->
        \*     LET F[s \in DOMAIN _TETrace] ==
        \*         IF s = 1 THEN 0
        \*         ELSE IF _TETrace[s].probePos # _TETrace[s-1].probePos
        \*             THEN 1 + F[s-1] ELSE F[s-1]
        \*     IN F[_TEPosition - 1]
    ]

=============================================================================



Parsing and semantic processing can take forever if the trace below is long.
 In this case, it is advised to uncomment the module below to deserialize the
 trace from a generated binary file.

\*
\*---- MODULE ThreadPool_TETrace ----
\*EXTENDS IOUtils, ThreadPool, TLC
\*
\*trace == IODeserialize("ThreadPool_TTrace_1796082636.bin", TRUE)
\*
\*=============================================================================
\*

---- MODULE ThreadPool_TETrace ----
EXTENDS ThreadPool, TLC

trace == 
    <<
    ([todo |-> 0,spawned |-> 0,pc |-> <<"none", "none", "none">>,waiting |-> 0,max |-> 2,io |-> <<FALSE, FALSE, FALSE>>,acceptLoop |-> "checking",trimRequested |-> 0,probePos |-> 0,probe |-> "none"]),
    ([todo |-> 0,spawned |-> 0,pc |-> <<"none", "none", "none">>,waiting |-> 0,max |-> 2,io |-> <<FALSE, FALSE, FALSE>>,acceptLoop |-> "accepting",trimRequested |-> 0,probePos |-> 0,probe |-> "none"]),
    ([todo |-> 1,spawned |-> 1,pc |-> <<"top", "none", "none">>,waiting |-> 0,max |-> 2,io |-> <<FALSE, FALSE, FALSE>>,acceptLoop |-> "checking",trimRequested |-> 0,probePos |-> 0,probe |-> "none"]),
    ([todo |-> 0,spawned |-> 1,pc |-> <<"app", "none", "none">>,waiting |-> 0,max |-> 2,io |-> <<FALSE, FALSE, FALSE>>,acceptLoop |-> "checking",trimRequested |-> 0,probePos |-> 0,probe |-> "none"]),
    ([todo |-> 0,spawned |-> 1,pc |-> <<"top", "none", "none">>,waiting |-> 0,max |-> 2,io |-> <<FALSE, FALSE, FALSE>>,acceptLoop |-> "checking",trimRequested |-> 0,probePos |-> 0,probe |-> "none"]),
    ([todo |-> 0,spawned |-> 1,pc |-> <<"top", "none", "none">>,waiting |-> 0,max |-> 2,io |-> <<FALSE, FALSE, FALSE>>,acceptLoop |-> "accepting",trimRequested |-> 0,probePos |-> 0,probe |-> "none"]),
    ([todo |-> 1,spawned |-> 2,pc |-> <<"top", "top", "none">>,waiting |-> 0,max |-> 2,io |-> <<FALSE, FALSE, FALSE>>,acceptLoop |-> "checking",trimRequested |-> 0,probePos |-> 0,probe |-> "none"]),
    ([todo |-> 0,spawned |-> 2,pc |-> <<"top", "app", "none">>,waiting |-> 0,max |-> 2,io |-> <<FALSE, FALSE, FALSE>>,acceptLoop |-> "checking",trimRequested |-> 0,probePos |-> 0,probe |-> "none"]),
    ([todo |-> 0,spawned |-> 2,pc |-> <<"top", "marking", "none">>,waiting |-> 0,max |-> 2,io |-> <<FALSE, TRUE, FALSE>>,acceptLoop |-> "checking",trimRequested |-> 0,probePos |-> 0,probe |-> "none"]),
    ([todo |-> 0,spawned |-> 2,pc |-> <<"idle", "marking", "none">>,waiting |-> 1,max |-> 2,io |-> <<FALSE, TRUE, FALSE>>,acceptLoop |-> "checking",trimRequested |-> 0,probePos |-> 0,probe |-> "none"]),
    ([todo |-> 0,spawned |-> 2,pc |-> <<"idle", "marking", "none">>,waiting |-> 1,max |-> 2,io |-> <<FALSE, TRUE, FALSE>>,acceptLoop |-> "accepting",trimRequested |-> 0,probePos |-> 0,probe |-> "none"]),
    ([todo |-> 0,spawned |-> 2,pc |-> <<"idle", "app", "none">>,waiting |-> 1,max |-> 2,io |-> <<FALSE, TRUE, FALSE>>,acceptLoop |-> "accepting",trimRequested |-> 0,probePos |-> 0,probe |-> "none"]),
    ([todo |-> 0,spawned |-> 2,pc |-> <<"woken", "app", "none">>,waiting |-> 1,max |-> 2,io |-> <<FALSE, TRUE, FALSE>>,acceptLoop |-> "accepting",trimRequested |-> 1,probePos |-> 0,probe |-> "none"]),
    ([todo |-> 0,spawned |-> 2,pc |-> <<"woken", "app", "none">>,waiting |-> 1,max |-> 2,io |-> <<FALSE, TRUE, FALSE>>,acceptLoop |-> "accepting",trimRequested |-> 2,probePos |-> 0,probe |-> "none"]),
    ([todo |-> 0,spawned |-> 1,pc |-> <<"none", "app", "none">>,waiting |-> 0,max |-> 2,io |-> <<FALSE, TRUE, FALSE>>,acceptLoop |-> "accepting",trimRequested |-> 1,probePos |-> 0,probe |-> "none"]),
    ([todo |-> 1,spawned |-> 2,pc |-> <<"top", "app", "none">>,waiting |-> 0,max |-> 2,io |-> <<FALSE, TRUE, FALSE>>,acceptLoop |-> "checking",trimRequested |-> 1,probePos |-> 1,probe |-> "queued"]),
    ([todo |-> 1,spawned |-> 1,pc |-> <<"none", "app", "none">>,waiting |-> 0,max |-> 2,io |-> <<FALSE, TRUE, FALSE>>,acceptLoop |-> "checking",trimRequested |-> 0,probePos |-> 1,probe |-> "queued"]),
    ([todo |-> 1,spawned |-> 1,pc |-> <<"none", "app", "none">>,waiting |-> 0,max |-> 2,io |-> <<FALSE, TRUE, FALSE>>,acceptLoop |-> "sleeping",trimRequested |-> 0,probePos |-> 1,probe |-> "queued"])
    >>
----


=============================================================================

---- CONFIG ThreadPool_TTrace_1796082636 ----
CONSTANTS
    MinThreads = 0
    MaxThreadsValues = { 2 }
    InitialMaxThreads = 2
    MaxIOThreads = 0
    AutoTrim = TRUE
    SpuriousWakeups = FALSE

PROPERTY
    _prop

CHECK_DEADLOCK
    \* CHECK_DEADLOCK off because of PROPERTY or INVARIANT above.
    FALSE

INIT
    _init

NEXT
    _next

CONSTANT
    _TETrace <- _trace

ALIAS
    _expression
=============================================================================
\* Generated on Tue Dec 01 08:50:37 JST 2026