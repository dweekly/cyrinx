# Running measurements over the air

## In plain English

These are the settings and commands for measuring real sound between a Mac and a phone. Two warnings
first: most commands here **play loud sound**, and the volume and placement values belong to one Mac
and two phones, so work them out again for yours. For the current link between devices apart on a
desk, use the tools described in [LIVE_LINK.md](LIVE_LINK.md); most of this page is about the older
touching-distance measurements. Technical terms are explained in the [glossary](GLOSSARY.md).

## Bench quick-start (OTA measurements)

- **Hardware:** MacBook Pro ↔ Pixel 7a over USB (`adb`), or iPhone via
  `xcrun devicectl` (see [IOS_HIL.md](IOS_HIL.md)). All published numbers were measured
  on an **M4 MacBook Pro**; gain-staging constants and geometry cells are
  machine-specific and must be re-derived on any other Mac.
- **Python env** (all Python work happens in the venv, never system-wide):
  `python3 -m venv .venv && .venv/bin/pip install numpy scipy sounddevice`.
- **Rebuild the library dylib:** clang one-liner in the header of
  `scratch/hw20k/clib.py`.
- **Offline self-tests (no hardware, no sound emitted):**
  `.venv/bin/python3 scratch/hw20k/sounder.py selftest`, `mfsk.py`,
  `freqresp.py selftest`, `env_sweep.py selftest`, and `clib.py` (digital
  loopback of the shipped C codec).
- **Smoke test (emits audio):** `.venv/bin/python3 scratch/hw20k/harness.py smoke`.
- **Adaptive loop (emits audio):** `.venv/bin/python3 scratch/hw20k/adaptive.py <label>`.
- **Historical 1.x M4 settings:** Mac output 100%, Mac input ~22/100 (clips
  above), phone media volume max. A historical good geometry placed the phone
  face-down on soft cloth over the function-key area, charge port toward the
  Mac speakers (historical 38.4 kbps console aggregate to 46.915 kbps
  post-sounding ordered PHY payload rate, depending on the profile and evidence
  contract).
- **Pixel Cyrinx 2.0 evidence envelope:** MacBook built-in left speaker only,
  output 50%, waveform peak 0.18, Pixel face-up on 0.5-inch soft cloth above
  the left function-key area, bottom mic near the speaker, and 48 kHz stereo
  `UNPROCESSED` capture. These are retained route qualifications, not universal
  defaults or an acoustic-exposure rating. Re-derive them after any device,
  pose, route, room, or level change.

  Overhanging the mic into the keyboard well is reverberant (the MRC-carried
  11.366 kbps cell); the desk plane below a laptop stand is shadowed — the
  speakers fire upward — and degrades to the 138 bps floor.
