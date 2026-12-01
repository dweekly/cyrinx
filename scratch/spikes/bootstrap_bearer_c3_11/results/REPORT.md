# C3-11 bootstrap bearer spike: results

Simulated and retained-replay results only; none of this is over-the-air evidence.

Selected: **RS(15,11) MFSK floor** (decision step 4; challenger representative `dcss-legacy-band`).

## Bar per configuration

| Config | worst B99 (s) | worst cell | false deliveries | p99 latency (ms) | chunk-invariant | wrong payloads | meets bar |
|---|---|---|---|---|---|---|---|
| dcss-legacy-band | inf | measured-2p5ft-after-level-drop-m2p-att0 | 0 | 900.23 | False | 0 | False |
| dcss-in-band | inf | measured-2p5ft-after-level-drop-m2p-att0 | 0 | 857.96 | False | 0 | False |
| mfsk | inf | measured-2p5ft-after-level-drop-m2p-att0 | 0 | 72.92 | True | 0 | False |

## Beacon (16 B) delivery per cell

Delivered / trials, with the genie-timing decode count in brackets; B99 in seconds (inf = not reachable).

| Cell | req | dcss-legacy-band | dcss-in-band | mfsk |
|---|---|---|---|---|
| measured-2p5ft-after-level-drop-m2p-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [6] B99 inf |
| measured-2p5ft-run1-m2p-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 69/100 [69] B99 7.38 |
| measured-2p5ft-run1-p2m-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-2p5ft-run2-m2p-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 43/100 [52] B99 14.76 |
| measured-2p5ft-run2-p2m-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-evening-run1-m2p-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [54] B99 inf |
| measured-evening-run1-p2m-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-rotated-run1-m2p-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 78/100 [81] B99 4.92 |
| measured-rotated-run1-p2m-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-2p5ft-after-level-drop-m2p-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [11] B99 inf |
| measured-2p5ft-run1-m2p-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 73/100 [68] B99 6.15 |
| measured-2p5ft-run1-p2m-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-2p5ft-run2-m2p-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 32/100 [53] B99 22.14 |
| measured-2p5ft-run2-p2m-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-evening-run1-m2p-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [57] B99 inf |
| measured-evening-run1-p2m-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-rotated-run1-m2p-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 76/100 [79] B99 6.15 |
| measured-rotated-run1-p2m-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-2p5ft-after-level-drop-m2p-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [3] B99 inf |
| measured-2p5ft-run1-m2p-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 42/100 [56] B99 14.76 |
| measured-2p5ft-run1-p2m-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-2p5ft-run2-m2p-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 1/100 [48] B99 inf |
| measured-2p5ft-run2-p2m-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-evening-run1-m2p-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [44] B99 inf |
| measured-evening-run1-p2m-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-rotated-run1-m2p-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 61/100 [81] B99 8.61 |
| measured-rotated-run1-p2m-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| synth-desk-m2p-snr20 | yes | 0/100 [0] B99 inf | 19/100 [37] B99 10.03 | 95/100 [95] B99 3.69 |
| synth-desk-m2p-snr10 | yes | 0/100 [0] B99 inf | 5/100 [36] B99 60.74 | 90/100 [90] B99 3.69 |
| synth-desk-m2p-snr0 | no | 0/100 [0] B99 inf | 0/100 [2] B99 inf | 33/100 [33] B99 20.91 |
| synth-desk-p2m-snr20 | yes | 0/100 [0] B99 inf | 27/100 [6] B99 6.30 | 62/100 [62] B99 8.61 |
| synth-desk-p2m-snr10 | yes | 0/100 [0] B99 inf | 19/100 [7] B99 10.03 | 56/100 [56] B99 9.84 |
| synth-desk-p2m-snr0 | no | 0/100 [0] B99 inf | 0/100 [2] B99 inf | 33/100 [32] B99 20.91 |
| synth-near-m2p-snr20 | yes | 7/100 [10] B99 37.82 | 52/100 [79] B99 2.58 | 100/100 [100] B99 2.46 |
| synth-near-m2p-snr10 | yes | 11/100 [15] B99 20.63 | 40/100 [78] B99 3.72 | 100/100 [100] B99 2.46 |
| synth-near-m2p-snr0 | no | 2/100 [4] B99 239.23 | 21/100 [54] B99 8.88 | 95/100 [95] B99 3.69 |
| interferer-7300-synth-desk-m2p-snr20 | yes | 0/100 [0] B99 inf | 0/100 [2] B99 inf | 73/100 [73] B99 6.15 |
| interferer-20100-synth-desk-m2p-snr20 | yes | 0/100 [0] B99 inf | 0/100 [36] B99 inf | 96/100 [96] B99 2.46 |
| clock-m60-synth-near-m2p-snr20 | yes | 0/100 [0] B99 inf | 43/100 [61] B99 3.44 | 100/100 [100] B99 2.46 |
| clock-p60-synth-near-m2p-snr20 | yes | 0/100 [0] B99 inf | 54/100 [65] B99 2.29 | 100/100 [100] B99 2.46 |
| b2b-run1-m2p | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 67/100 [62] B99 7.38 |
| b2b-run1-p2m | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| awgn-snr10 | no | 16/100 [15] B99 12.61 | 60/100 [87] B99 2.00 | 100/100 [100] B99 2.46 |
| awgn-snr0 | no | 4/100 [10] B99 83.66 | 21/100 [64] B99 8.88 | 100/100 [100] B99 2.46 |

## Net control goodput at 99% (G99, bit/s), required cells

| Config | class | frame airtime (ms) | worst G99 | median G99 | cells with G99 = 0 |
|---|---|---|---|---|---|
| dcss-legacy-band | beacon (16 B) | 186.5 | 0.0 | 0.0 | 28/30 |
| dcss-legacy-band | ack (8 B) | 143.8 | 0.0 | 0.0 | 24/26 |
| dcss-legacy-band | capability (64 B) | 442.5 | 0.0 | 0.0 | 25/26 |
| dcss-in-band | beacon (16 B) | 186.5 | 0.0 | 0.0 | 22/30 |
| dcss-in-band | ack (8 B) | 143.8 | 0.0 | 0.0 | 20/26 |
| dcss-in-band | capability (64 B) | 442.5 | 0.0 | 0.0 | 22/26 |
| mfsk | beacon (16 B) | 1130.0 | 0.0 | 13.0 | 13/30 |
| mfsk | ack (8 B) | 890.0 | 0.0 | 1.3 | 12/26 |
| mfsk | capability (64 B) | 3170.0 | 0.0 | 0.5 | 13/26 |

## False acquisition

| Corpus | Config | hours | integrity-valid deliveries | acquisition events / h |
|---|---|---|---|---|
| retained-bulk-ofdm | dcss-in-band | 1.784 | 0 | 0.0 |
| retained-bulk-ofdm | dcss-legacy-band | 1.784 | 0 | 0.0 |
| retained-bulk-ofdm | mfsk | 1.784 | 0 | 0.0 |
| retained-room-tone | dcss-in-band | 1.0 | 0 | 0.0 |
| retained-room-tone | dcss-legacy-band | 1.0 | 0 | 0.0 |
| retained-room-tone | mfsk | 1.0 | 0 | 0.0 |
| synthesized-pink | dcss-in-band | 1.0 | 0 | 0.0 |
| synthesized-pink | dcss-legacy-band | 1.0 | 0 | 0.0 |
| synthesized-pink | mfsk | 1.0 | 0 | 0.0 |
| synthesized-white | dcss-in-band | 1.0 | 0 | 0.0 |
| synthesized-white | dcss-legacy-band | 1.0 | 0 | 0.0 |
| synthesized-white | mfsk | 1.0 | 0 | 0.0 |

Retained room tone: 120 s unique from 15 arrays, tiled to 1 h. Retained bulk OFDM recordings: 107.1 min from 371 arrays.

