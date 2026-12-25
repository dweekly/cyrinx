- **The second phone's next message no longer waits when it is sent right after a
  receipt.** The device that did not open the connection keeps its turn for 150 ms
  after a receipt, so what the application sends on being told goes at once. In
  simulation a short text then took 2.5 seconds from sending to its receipt, not 4.8
  ([docs](/docs/SESSION_ENGINE.md)). A longer message goes in that turn too, without
  asking for more time first: 5,000 bytes took 11.5 seconds, not 15.6.
- **A device that found the start of a sound late no longer waits after the sound is
  over** before it answers ([docs](/docs/LIVE_LINK.md)).
