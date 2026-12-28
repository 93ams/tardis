---- MODULE LeaseEvents ----
\* Which action of Lease an event of src/tests/tla_test.zig is.
EXTENDS Lease
TardisStep(e) ==
  \/ e.event = "acquire" /\ Acquire(e.who)
  \/ e.event = "write" /\ Write(e.who)
  \/ e.event = "release" /\ Release(e.who)
  \/ e.event = "expire" /\ Expire(e.who)
====
