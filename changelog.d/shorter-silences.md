- **A lost sound costs a shorter silence.** With `CYRINX_SESSION_SPEAK_UP`, which
  the link sets with the compact control frame, the side that lent a turn takes it
  back after one answer time of silence instead of after the whole lease. And a
  device that took the end of its own last sound for the start of a long one stops
  waiting for it once the peer is heard to say something else. With one sound in
  ten lost and both sides sending 40-byte texts, the mean time from send to receipt
  fell from 7.6 to 5.4 seconds and the longest from 73 to 24 (simulated, 144 texts).
  Nothing changes when nothing is lost
  ([docs](/docs/SESSION_ENGINE.md#connections-and-turns)).
