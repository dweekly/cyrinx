- **A noisy first microphone no longer loses the frame** (2026-12-24): when a
  two-microphone desk frame is incomplete, the receiver now also decodes the
  second microphone alone and adds what it finds. In simulated rooms with the
  first microphone noisy from a quarter of the way in, 1,091 of 1,940 blocks
  arrived instead of none
  (PR #316, [study](/docs/research/second-microphone-2026-12-24.md)).
