- **The shortest bulk sound holds up better in motion**, when a receiver that
  listens for several formats is told to follow echoes on it. In 40 simulated
  rooms, still and moving, with one and two microphones, 233 of 240 frames of
  profile 17 arrived whole, against 201 without. The receiver first checks that the
  sound has ended, so the slow decoder does not run on the start of longer sounds:
  in ten rooms those were read as before, in the same processor time. The worst
  case took 5 s of it. Internal, and nothing asks for it yet
  ([docs/STREAM_RX.md](/docs/STREAM_RX.md),
  [PR 331](https://github.com/dweekly/cyrinx/pull/331)).
- **Echoes of a short frame cost no more decoding.** A chirp inside a frame that
  arrived whole is recognised as an echo when the sender cannot have stopped
  before it.
