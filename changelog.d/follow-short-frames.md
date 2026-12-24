- **The shortest bulk sound holds up better in motion**, when a receiver that
  listens for several formats is told to follow echoes on it. In 40 simulated
  rooms, still and moving, with one and two microphones, 237 of 240 frames of
  profile 17 arrived whole, against 202 without; longer sounds were read as before
  and took about 0.05 s more processor time each on average. The receiver first
  checks that the sound has ended, so the slow decoder does not run on the start
  of most longer sounds. Internal, and nothing asks for it yet
  ([docs/STREAM_RX.md](/docs/STREAM_RX.md)).
