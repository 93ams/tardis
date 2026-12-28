---- MODULE LeaseQuiet ----
\* As LeaseEvents, of a program that does not say when a lease expired:
\* the event is nothing, and expiring is a step that can come at any time.
EXTENDS Lease
TardisStep(e) ==
  \/ e.event = "acquire" /\ Acquire(e.who)
  \/ e.event = "write" /\ Write(e.who)
  \/ e.event = "release" /\ Release(e.who)
  \/ e.event = "expire" /\ UNCHANGED vars
TardisHidden == \E c \in Clients : Expire(c)
====
