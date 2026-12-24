- **A compact control frame** (PR #272, off by default): beacons, turns and
  receipts can travel as one coded OFDM frame of 0.64 to 0.81 s instead of a
  whole 4-second bulk frame. In simulation a short message each way with receipts
  takes about 28 s from a cold start instead of about 69 s. Simulation only
  ([frame](/docs/CONTROL_BEARER.md), [link](/docs/LIVE_LINK.md)).
