#!/usr/bin/env python3
"""Generate the control-bearer (C3-12) fixtures from the Python reference modem.

The Python floor modem in scratch/hw20k (rs16.py, mfsk.py) is the reference the C control
bearer is checked against. This script runs it and writes what the Swift tests compare:

  rs16   Tests/Fixtures/control/rs16_vectors.json: encodings of seeded random messages at
         every codeword length, and decodes of seeded corrupted codewords (in budget, at the
         budget edge and beyond it, with and without erasures) with rs16.decode's answer.

The output is deterministic (fixed seeds, sorted keys), so rerunning the command on an
unchanged reference rewrites identical files:

  .venv/bin/python scripts/gen-control-fixtures.py rs16
"""
import argparse
import json
import random
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scratch/hw20k"))
import rs16  # noqa: E402

OUT = ROOT / "Tests/Fixtures/control"
NSYM = 4


def rs16_vectors():
    rng = random.Random(0xC312)
    encodes = []
    for n in range(NSYM + 1, 16):
        for _ in range(20):
            msg = [rng.randrange(16) for _ in range(n - NSYM)]
            encodes.append({"message": msg, "codeword": rs16.encode(msg, NSYM)})
    decodes = []
    # (errors, erasures) cells: every in-budget cell, the cells just past the budget, and
    # heavier overloads where the decoder must refuse or miscorrect without crashing.
    cells = [(e, f) for e in range(3) for f in range(5) if 2 * e + f <= NSYM]
    cells += [(3, 0), (2, 1), (1, 3), (0, 5), (4, 0), (5, 0), (3, 2), (6, 0)]
    for n in (15, 11, 7, 5):
        for e, f in cells:
            if e + f > n:
                continue
            for _ in range(30 if n == 15 else 8):
                msg = [rng.randrange(16) for _ in range(n - NSYM)]
                cw = rs16.encode(msg, NSYM)
                pos = rng.sample(range(n), e + f)
                bad = list(cw)
                for p in pos[:e]:
                    bad[p] ^= rng.randrange(1, 16)
                # an erased symbol may or may not hold an error
                for p in pos[e:]:
                    bad[p] ^= rng.randrange(0, 16)
                erasures = sorted(pos[e:])
                got = rs16.decode(bad, NSYM, erase_pos=erasures) if f <= NSYM else None
                decodes.append({"received": bad, "erasures": erasures, "errors": e,
                                "sent": cw, "expected": got})
    return {"format": "cyrinx-rs16-vectors-v1", "field": "GF(16), x^4+x+1, alpha=2, fcr=0",
            "parity": NSYM, "generator": "scripts/gen-control-fixtures.py rs16",
            "reference": "scratch/hw20k/rs16.py", "encodes": encodes, "decodes": decodes}


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("what", choices=["rs16"])
    args = parser.parse_args()
    OUT.mkdir(parents=True, exist_ok=True)
    if args.what == "rs16":
        path = OUT / "rs16_vectors.json"
        path.write_text(json.dumps(rs16_vectors(), sort_keys=True, separators=(",", ":")) + "\n")
        print(f"wrote {path.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
