- **Two phones lying still use the faster long sound more often** ([#403](https://github.com/dweekly/cyrinx/pull/403)).
  The sender now accepts a peer heard at 14 dB
  (was 15) and a clarity that wavers by less than 1.5 dB (was 0.6) between control sounds. Simulated, a 10,800-byte
  message is confirmed after 13.5 s on average instead of 14.1; between held phones the gain is within chance.
  Between a Pixel 7a and a Moto G in one garage, together with two other changes, 21,318 bytes from the Pixel took
  17.6 and 17.7 s, before that 44.8 in one run.
- **The live link reports how clearly it hears the other device:** `heard_least_cdb` and `heard_most_cdb` in its snapshot,
  over the last four control sounds, in hundredths of a decibel.
