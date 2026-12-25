# Cyrinx architecture decisions

An architecture decision record (ADR) says what was decided, why, and what was turned down, so that
nobody has to work it out again. These cover the shape of Cyrinx 3.0: what is written in C and what in
Swift or Kotlin, which thread may do what, what runs on the phone, how the code is split up, and what
an app sees.

These records freeze the Cyrinx 3.0 architectural contract. A later pull request
may refine an implementation detail, but changing one of these decisions
requires a superseding ADR and an explicit compatibility impact.

| ADR | Decision | In plain words |
|---|---|---|
| [0001](0001-canonical-ownership-and-versioning.md) | Canonical ownership and independent version axes | The C code alone decides how the modem and the protocol behave; Swift and Kotlin offer it to apps and do the platform's work, such as audio. The package, the C interface, the signal's format, the policies and the diagnostic files are versioned separately, and each profile has a fixed number and fingerprint |
| [0002](0002-executor-and-thread-ownership.md) | Executor, thread, effect, and queue ownership | A session's state changes in one order, one step at a time, even when signal processing runs beside it. The audio callback moves samples and never waits; every queue has a fixed size and a stated rule for when it is full |
| [0003](0003-processing-boundaries.md) | On-device production processing and host-assisted tooling | A phone must decode what it hears by itself. Decoding its recordings on a computer is for research and tests, and has to be labelled so |
| [0004](0004-module-boundaries.md) | Module responsibilities and dependency direction | The code is split into layers, and a lower layer never calls a higher one |
| [0005](0005-message-first-api.md) | Message-first public vocabulary and delivery evidence | An app sends whole messages, not a stream of bytes, and is told what is really known about each: a message that has only been played is not called delivered |
| [0006](0006-session-initiation.md) | Staged, cost-bounded session initiation and negotiated posture | By this design, devices can swap small messages without a long sound test first. Either one may ask for more measuring when it needs it, usually before a large transfer. The live link does not measure this way yet |

The normative lifecycle, connection, transfer, event-generation, snapshot, and
error rules shared by these ADRs are in the
[Cyrinx 3.0 semantic contract](../CYRINX_3_SEMANTIC_CONTRACT.md).
