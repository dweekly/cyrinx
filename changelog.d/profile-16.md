- **A frame with room to spare repeats its blocks.** A short message, or the last
  few pieces of a long one, used to be padded with filler. Now the pieces go out
  again until the frame is full, so a piece sent twice survives the loss of one
  copy. The gain is simulated only ([PR 300](https://github.com/dweekly/cyrinx/pull/300)).
- **Profile 16**, experimental: four times the bytes of profile 14 in a frame
  of about the same length. The 44 blocks of a 10.8 KB message fit in one frame of 4.5 s.
  Between two still phones in one garage every block of it arrived, 282 of 282
  each way; nothing uses it by default
  ([docs/DESK_PROFILES.md](/docs/DESK_PROFILES.md),
  [PR 300](https://github.com/dweekly/cyrinx/pull/300)).
