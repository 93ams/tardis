---- MODULE Lease ----
\* A lock that is held for a time. Only its holder may write.
CONSTANT Clients
VARIABLES holder, written
vars == <<holder, written>>

Nobody == 0

Init == holder = Nobody /\ written = Nobody

Acquire(c) == holder = Nobody /\ holder' = c /\ UNCHANGED written
Write(c) == holder = c /\ written' = c /\ UNCHANGED holder
Release(c) == holder = c /\ holder' = Nobody /\ UNCHANGED written
Expire(c) == holder = c /\ holder' = Nobody /\ UNCHANGED written

Next == \E c \in Clients : Acquire(c) \/ Write(c) \/ Release(c) \/ Expire(c)
Spec == Init /\ [][Next]_vars
====
