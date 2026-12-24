"""Shipped receiver, then turbo2 where it lost blocks, over random simulated rooms: OUT FROM TO [profiles] [speeds]."""
import json, sys, time
from concurrent.futures import ProcessPoolExecutor
from dataclasses import replace
import pathlib; sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "sim"))
from receiver import *
import rooms, study
from core import core
def one(a):
    seed, p, v = a
    room = replace(study.room_for(seed), motion="hand" if v else "still", speed=v); resp = rooms.Response(room)
    w, pl = core().encode(p, seed); x = rooms.render(w, room, resp); s = core().batch(p, x, pl); t = time.time(); new, wrong = s.ok, 0
    if s.ok < s.blocks:
        f = Steady(config(p), x)
        if f.ok:
            _, out, mask = decode(f.cfg, f); same = (out == pl.reshape(-1, 256)).all(1)
            new, wrong = int((same & (mask == 1)).sum()), int((~same & (mask == 1)).sum())
    return dict(seed=seed, profile=p, speed=v, blocks=s.blocks, shipped=s.ok, new=new, wrong=wrong, sec=time.time() - t, snr=room.snr_db,
                rt60=room.rt60, noise=room.noise, dr=rooms.direct_to_reverberant_db(room, resp))
if __name__ == "__main__":
    core(); lib(); out = open(sys.argv[1], "a")
    ps = [int(q) for q in (sys.argv[4] if len(sys.argv) > 4 else "14,12").split(",")]; vs = [float(q) for q in (sys.argv[5] if len(sys.argv) > 5 else "0,.01,.03,.1").split(",")]
    with ProcessPoolExecutor(4) as e:
        for r in e.map(one, [(s, p, v) for s in range(int(sys.argv[2]), int(sys.argv[3])) for p in ps for v in vs]): out.write(json.dumps(r) + "\n"); out.flush()
