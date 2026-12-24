# Decoder comparison bench

## In plain English

Use this after changing the decoder for speed. It decodes the same made-up frames with the old
and the new code, says whether anything came out differently, and times both.

```sh
.venv/bin/python scratch/decoder_bench/compare.py origin/main
.venv/bin/python scratch/decoder_bench/compare.py origin/main --profile 12 --repeats 10
```

The frames cover every registered profile, one and two microphones and five noise levels, so that
some decode whole, some in part and some not at all. Silence, NaN, infinity, a noiseless frame and
three constellations no profile uses are included. The run fails if any payload byte, block
validity, microphone choice, status or transmitted sample differs, including in frames that fail to
decode, or if an error measure moves by more than one part in a billion.

Everything here is SIMULATED. It shows that two builds agree, not that either works in a room.
Times are thread CPU time and the least of the repeats; on a shared machine they still wander by
tens of percent, so compare ratios from one run rather than times from two.
