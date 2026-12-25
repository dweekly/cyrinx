- **After a lost sound in the middle of a long message, the device that opened the
  connection no longer stays silent for up to 30 seconds.** It says after about four
  seconds what is missing. In simulation with one sound in ten lost, the slowest of 192
  messages of 2,500 bytes took 58 seconds, not 100
  ([docs](/docs/SESSION_ENGINE.md)).
- **Something that sounds like the start of a data frame no longer hides a real one that
  begins after it** ([docs](/docs/STREAM_RX.md)).
