- **One receiver can listen for several sound formats.** Formats that begin with
  the same chirp share one streaming receiver, and each frame is read as soon as
  its own length has arrived. This is a step towards shorter sounds for short
  messages; it is internal, and nothing uses it yet
  ([docs/STREAM_RX.md](/docs/STREAM_RX.md)).
