- **A lost sound costs a shorter silence.** With `CYRINX_SESSION_SPEAK_UP`, which
  the link sets with the compact control frame, the side that lent a turn takes it
  back after 3 seconds without a sound (4.4 after a long sound, or the second time
  in a row) instead of after the whole lease, unless a repair or a last receipt
  depends on that turn. With one
  sound in ten lost and both sides sending 40-byte texts, the mean time from send
  to receipt fell from 9.1 to 5.6 seconds and the slowest tenth from 16.4 to 13.0
  (simulated, 216 texts), and for 2,000 bytes the mean fell from 24.5 to 16.1
  seconds. A message whose sender still announces it is given up later,
  after as many repeats as the receiver has rounds ([docs](/docs/SESSION_ENGINE.md#connections-and-turns)).
