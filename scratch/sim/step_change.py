#!/usr/bin/env python3
"""Does the receiver hold one channel estimate for the whole frame? SIMULATED.

One echo moves by a few millimetres in a single 10 ms step, and only the moment of the step
changes. If the estimate is held, a step before the training symbols costs nothing and the same
step after them breaks the frame.

  python step_change.py
"""
import numpy as np

import channel
from channel import LEAD, SPEED, SR, TAIL
from core import CHIRP_TO_TRAINING, core
from study import CLOCK_CORRECTED, RELEASED

RAMP = 480        # samples
STEPS_MM = (1, 2, 4, 8, 16)
CASES = ((12, 0.4), (12, 0.6), (11, 0.6), (14, 0.6))  # profile, echo relative to the direct sound


def moments(frame):
    return {"before the training": CHIRP_TO_TRAINING // 3, "just after it": 30000, "half way": frame // 2,
            "in the last tenth": int(0.9 * frame)}


def capture(wave, at, mm, gain, seed=1, delay=480.0, snr_db=30.0):
    """A still direct sound and an echo that lengthens by `mm` between samples `at` and `at` + RAMP."""
    n = LEAD + len(wave) + TAIL + 600
    since, fine = np.arange(n) - LEAD, channel.oversampled(wave)
    moved = delay + mm / 1000 / SPEED * SR * np.clip((since - at) / RAMP, 0, 1)
    x = channel.sample_at(fine, since) + gain * channel.sample_at(fine, since - moved)
    power = np.mean(x[LEAD:LEAD + len(wave)] ** 2)
    x += np.random.default_rng([18, seed]).normal(size=n) * np.sqrt(power) * 10 ** (-snr_db / 20)
    return (x * 0.5 / np.max(np.abs(x))).astype(np.float32)


def main():
    print("Blocks decoded, released / clock-corrected receiver (SIMULATED)\n")
    print("| Profile | Echo | Step taken | " + " | ".join(f"{mm} mm" for mm in STEPS_MM) + " |")
    print("|" + " --- |" * (3 + len(STEPS_MM)))
    for profile, gain in CASES:
        wave, payload = core().encode(profile, 1)
        for name, at in moments(len(wave)).items():
            out = []
            for mm in STEPS_MM:
                x = capture(wave, at, mm, gain)
                out.append(" / ".join(str(core().batch(profile, x, payload, receiver=r).ok)
                                      for r in (RELEASED, CLOCK_CORRECTED)))
            print(f"| {profile} | {gain} | {name} | " + " | ".join(out) + " |")


if __name__ == "__main__":
    main()
