- **One receiver can listen for several sound formats.** Formats that begin with
  the same chirp share one streaming receiver, and each frame is read as soon as
  its own length has arrived. This is a step towards shorter sounds for short
  messages; it is internal, and nothing uses it yet
  ([docs/STREAM_RX.md](/docs/STREAM_RX.md)).
- **Profiles 17 and 18**, experimental: short sounds for small messages and
  repairs, 744 bytes in 1.4 s and 2,976 bytes in 1.7 s. Between two still phones
  in one garage they lost nothing except one frame under a burst of outside
  noise. Nothing uses them by default
  ([docs/DESK_PROFILES.md](/docs/DESK_PROFILES.md)).
