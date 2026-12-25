- **A live receiver spends a limited time on moving echoes.** The streaming receiver
  now ends the echo-following decode of one frame after a fixed amount of work, since
  the link's audio waits meanwhile. SIMULATED, 14 rooms, profile 14 with the phone held
  or moving at 3 or 10 cm/s: the slowest frame took 1.5 s of processor time instead of 4.0
  (x86), and 71 of 84 frames arrived whole instead of 73. Decoding recordings has no such
  limit. Nothing asks for echo-following yet ([docs/STREAM_RX.md](/docs/STREAM_RX.md)).
- **A second microphone costs less.** Its echoes move as the first one's do, so the search
  for a starting point is done once.
- **A sound that begins just before a gap in the recording is noticed.** When less than a
  tenth of a second of a frame arrived before audio was lost, the receiver could miss
  its start, and the live link could then talk over the rest of the frame.
