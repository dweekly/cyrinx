- **When two devices connect, the second one's first text no longer waits a whole
  turn.** Its application hears of the connection as the first transmission is
  being prepared, so a text sent in answer just missed it. Starting cold, with a
  text each way, both receipts came after 11.3 instead of 14.9 seconds
  (simulated, mean of 200 starts)
  ([docs](/docs/SESSION_ENGINE.md#connections-and-turns)).
- **A reply sent soon after a long message was received goes out at once** instead
  of waiting up to 6 seconds for the other side's next offer. What the listener
  had heard before its own receipt was still counted as sound on the channel
  ([docs](/docs/SESSION_ENGINE.md#connections-and-turns)).
