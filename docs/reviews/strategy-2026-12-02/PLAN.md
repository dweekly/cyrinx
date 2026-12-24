# Plan: eleven unattended hours on the bench (2026-12-02)

**Why.** The strategy review ([synthesis](SYNTHESIS.md)) says the evidence is one desk and
the first things to learn need no new room: whether the merged code completes a cold
exchange at all, whether three claimed decoder defects are real, and how the link behaves
across more device pairs than the two tried so far. David is away for days to weeks and
cannot move hardware; he said to use any device-to-device combination on the bench,
including the attached iPhone, and that sound may be played (David, 2026-12-02).

**Stage.** Prototype-sized experiments inside an MVP repository; gates stay on.

**Decided by David on 2026-12-02** (see the [synthesis](SYNTHESIS.md)): the first score
is a short message completing from cold, both ways, by a deadline, and sustained rate is
second; the launch bar is a developer preview with a named envelope; iPhone is in scope
for 3.0, so a fifth lane builds the iOS streaming adapter.

**Lanes.**
1. *Air.* A cold-start scoreboard run from `main`: Mac with each Android phone, then
   phone to phone, then whatever the iPhone can run. Every attempt counted, failure stage
   recorded, continuous recordings kept. Then per-pair sweeps and packet recordings as a
   development corpus. One agent at a time holds the bench audio lock.
2. *Decoder defects, digital.* Tests for a late lock on a reflection stronger than the
   direct path, a dead primary microphone, and the self-echo gate against measured output
   latency. Fix what reproduces.
3. *Session engine.* The ten findings in issue #220 as regressions, a progress property on
   a lossless link, an "unconfirmed" outcome, no `abort()` in the library.
4. *Offline challengers.* Receive-side channel shortening against long guards, and a
   compact OFDM control frame against the C MFSK receiver, on recordings already retained
   and those lane 1 produces. Air trials of candidates follow lane 1.

**Gates (pass or fail).**
- `./scripts/check.sh`, `./scripts/test-sanitizers.sh`, `./scripts/test-research.sh`,
  `./scripts/check-claims.sh` on every code change that lands.
- Lane 1: a table in `docs/research/` in which every planned attempt appears with an
  outcome, reproducible from retained recordings and logs named in it.
- Lanes 2 and 3: each claimed defect has a test that fails before its fix and passes
  after, or a written result that it does not reproduce.
- Lane 4: the method and split written before any scored run. A receiver-only change is
  compared on identical recorded audio. Different waveforms cannot be: a recording of one
  waveform says nothing about another that was never played there, so they are compared
  by synthesizing each through the same measured impulse responses and noise, labelled
  simulated, and then by paired over-the-air trials.

**Out of scope.** A second room, the sealed corpus, live sounding sweeps, new chat
features, any change to registered profile numbers already released, the sealed evaluation set.

**What this cannot show.** Everything here is still one room. More device pairs and
poses-as-they-lie widen the device axis only.
