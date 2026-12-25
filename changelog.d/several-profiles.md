- **One receiver can listen for several sound formats.** Formats that begin with
  the same chirp share one streaming receiver, and each frame is read as soon as
  its own length has arrived. This is a step towards shorter sounds for short
  messages; it is internal, and nothing uses it yet
  ([docs/STREAM_RX.md](/docs/STREAM_RX.md),
  [PR 312](https://github.com/dweekly/cyrinx/pull/312)).
- **Profiles 17 and 18**, experimental: short sounds for small messages and
  repairs, 744 bytes in 1.4 s and 2,976 bytes in 1.7 s. Between two still phones
  in one garage they lost nothing except one frame under a burst of outside
  noise, with both of the Pixel's microphones; with one at a time profile 18
  lost a fifth of its blocks. Nothing uses them by default
  ([docs/DESK_PROFILES.md](/docs/DESK_PROFILES.md)).
- **A rule for which sound to use next**, internal and not used yet. The device
  that listens asks for a sturdy or a dense sound, from how good the path is
  (now measured over both microphones) and from what arrives; the device that
  sends picks the short or the long one. In an exploratory simulation choosing
  between profiles 14 and 16 cut the time for a 10.8 KB message from 23.9 to
  17.9 s.
- **Control message events say how good the path is** (`effective_snr_db`), at
  the end of the event. A program built with the older, shorter event still
  works and does not get the number.
