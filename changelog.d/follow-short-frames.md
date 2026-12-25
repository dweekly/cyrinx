- **Following moving echoes takes less time.** The echo-following receiver now
  starts from one typical guess, a phone held in a hand, and searches for a better
  one only if that fails. It gives up after six rounds without a valid block, or 20 in
  all. On 618 recorded frames these limits alone kept as many whole as before (471),
  lost 25 of 14,968 blocks, accepted no wrong one, and took a third less time on the
  frames that needed it. The guess more than halves the time where it fits
  ([PR 331](https://github.com/dweekly/cyrinx/pull/331)).
- **The streaming receiver can use it, for frames of the right format only.** A caller
  can mark formats for echo-following. The receiver runs it once per frame,
  after checking that the guard intervals are where that format has them and, when
  it listens for several formats, that the sound has ended. SIMULATED, 40 rooms: 233
  of 240 frames of profile 17 arrived whole, against 201. Internal, and nothing asks
  for it yet ([docs/STREAM_RX.md](/docs/STREAM_RX.md)).
- **With one microphone, echoes of a short frame cost no more decoding.** After a frame
  that arrived whole, a chirp in its first quarter of a second that is no louder is passed
  over as an echo.
