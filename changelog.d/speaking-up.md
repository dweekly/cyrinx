- **A quicker conversation with the compact control frame** (follow-up to
  PR #297): once both sides are quiet, the device that did not open the
  connection sends without waiting to be given a turn, and calls are spaced to
  collide less often. In simulation with a phone's 0.25 s delay, that device's
  40-byte text is confirmed after 3.1 s on average instead of about 8, and a
  cold start with a text and receipt each way averages about 13.5 s instead of
  17.1 (worst of 180: 35 s).
  Simulation only ([rules](/docs/SESSION_ENGINE.md#connections-and-turns),
  [settings](/docs/LIVE_LINK.md#engine-configuration)).
