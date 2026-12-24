- **Short texts in one sound** (PR #297), with the compact control frame only, off
  by default: a message of up to 238 bytes travels whole in 1.15 s instead of an
  announcement and a 4-second frame. Between two still phones in one quiet
  garage, a 40-byte text was confirmed a median 5.3 s after sending, against 26 s
  with default settings, and a cold start to a text each way with both receipts
  took 19 s against 57.5 s (12 and 6 starts, all passed; the slowest 51 and 64 s)
  ([results](/docs/LIVE_LINK.md#what-has-and-has-not-been-shown),
  [rules](/docs/SESSION_MESSAGES.md), [frame](/docs/CONTROL_BEARER.md)).
