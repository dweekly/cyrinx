- **A live receiver spends a limited time on moving echoes.** The streaming receiver
  now ends the echo-following decode of one frame after a fixed amount of work, since
  the link's audio waits meanwhile. It goes on from the ordinary decode instead of
  repeating it, and starts a second microphone where the first does best. Decoding
  recordings has no such limit. Nothing asks for echo-following yet
  ([docs/STREAM_RX.md](/docs/STREAM_RX.md),
  [PR 357](https://github.com/dweekly/cyrinx/pull/357)).
- **A sound that begins just before a gap in the recording is noticed.** When audio was
  lost within about 40 ms of the end of a frame's opening chirp, the receiver could
  miss the chirp, and the live link could then talk over the rest of the frame.
