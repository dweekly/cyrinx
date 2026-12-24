# C3-11 bootstrap bearer spike: results

Simulated and retained-replay results only; none of this is over-the-air evidence.

Selected: **RS(15,11) MFSK floor** (decision step 4; challenger representative `dcss-legacy-band`; stop reason: none; missing evidence items: 0).

## Bar per configuration

| Config | worst B99 (s) | worst cell | false deliveries | p99 latency (ms) | chunk-invariant | wrong payloads | meets bar |
|---|---|---|---|---|---|---|---|
| dcss-legacy-band | inf | b2b-run1-m2p | 0 | 697.06 | False | 0 | False |
| dcss-in-band | inf | b2b-run1-m2p | 0 | 857.96 | True | 0 | False |
| mfsk | inf | b2b-run1-p2m | 0 | 70.33 | True | 0 | False |

## Beacon (16 B) delivery per cell

Delivered / trials, with the genie-timing decode count in brackets; B99 in seconds (inf = not reachable).

| Cell | req | dcss-legacy-band | dcss-in-band | mfsk |
|---|---|---|---|---|
| measured-2p5ft-after-level-drop-m2p-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [7] B99 inf |
| measured-2p5ft-run1-m2p-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 52/100 [60] B99 11.07 |
| measured-2p5ft-run1-p2m-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-2p5ft-run2-m2p-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 44/100 [75] B99 13.53 |
| measured-2p5ft-run2-p2m-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-evening-run1-m2p-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [56] B99 inf |
| measured-evening-run1-p2m-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-rotated-run1-m2p-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 81/100 [81] B99 4.92 |
| measured-rotated-run1-p2m-att0 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-2p5ft-after-level-drop-m2p-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [12] B99 inf |
| measured-2p5ft-run1-m2p-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 50/100 [58] B99 11.07 |
| measured-2p5ft-run1-p2m-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-2p5ft-run2-m2p-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 52/100 [63] B99 11.07 |
| measured-2p5ft-run2-p2m-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-evening-run1-m2p-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [50] B99 inf |
| measured-evening-run1-p2m-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-rotated-run1-m2p-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 81/100 [82] B99 4.92 |
| measured-rotated-run1-p2m-att10 | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 1/100 [1] B99 inf |
| measured-2p5ft-after-level-drop-m2p-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [5] B99 inf |
| measured-2p5ft-run1-m2p-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 45/100 [66] B99 13.53 |
| measured-2p5ft-run1-p2m-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-2p5ft-run2-m2p-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 50/100 [68] B99 11.07 |
| measured-2p5ft-run2-p2m-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-evening-run1-m2p-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [41] B99 inf |
| measured-evening-run1-p2m-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| measured-rotated-run1-m2p-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 53/100 [80] B99 11.07 |
| measured-rotated-run1-p2m-att20 | no | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| synth-desk-m2p-snr20 | yes | 0/100 [0] B99 inf | 26/100 [54] B99 6.59 | 95/100 [95] B99 3.69 |
| synth-desk-m2p-snr10 | yes | 0/100 [0] B99 inf | 10/100 [48] B99 23.49 | 90/100 [90] B99 3.69 |
| synth-desk-m2p-snr0 | no | 0/100 [0] B99 inf | 0/100 [6] B99 inf | 35/100 [35] B99 19.68 |
| synth-desk-p2m-snr20 | yes | 0/100 [0] B99 inf | 26/100 [41] B99 6.59 | 62/100 [62] B99 8.61 |
| synth-desk-p2m-snr10 | yes | 0/100 [0] B99 inf | 17/100 [44] B99 11.46 | 56/100 [56] B99 9.84 |
| synth-desk-p2m-snr0 | no | 0/100 [0] B99 inf | 0/100 [38] B99 inf | 33/100 [33] B99 20.91 |
| synth-near-m2p-snr20 | yes | 8/100 [18] B99 31.52 | 54/100 [83] B99 2.29 | 100/100 [100] B99 2.46 |
| synth-near-m2p-snr10 | yes | 18/100 [27] B99 10.89 | 39/100 [81] B99 3.72 | 99/100 [99] B99 2.46 |
| synth-near-m2p-snr0 | no | 4/100 [7] B99 83.66 | 30/100 [77] B99 5.44 | 95/100 [95] B99 3.69 |
| interferer-7300-synth-desk-m2p-snr20 | yes | 0/100 [0] B99 inf | 0/100 [3] B99 inf | 69/100 [69] B99 7.38 |
| interferer-20100-synth-desk-m2p-snr20 | yes | 0/100 [0] B99 inf | 0/100 [55] B99 inf | 96/100 [96] B99 2.46 |
| clock-m60-synth-near-m2p-snr20 | yes | 0/100 [0] B99 inf | 27/100 [49] B99 6.30 | 100/100 [100] B99 2.46 |
| clock-p60-synth-near-m2p-snr20 | yes | 0/100 [0] B99 inf | 40/100 [56] B99 3.72 | 100/100 [100] B99 2.46 |
| b2b-run1-m2p | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 56/100 [69] B99 9.84 |
| b2b-run1-p2m | yes | 0/100 [0] B99 inf | 0/100 [0] B99 inf | 0/100 [0] B99 inf |
| awgn-snr10 | no | 16/100 [31] B99 12.61 | 59/100 [87] B99 2.00 | 100/100 [100] B99 2.46 |
| awgn-snr0 | no | 8/100 [19] B99 31.52 | 25/100 [71] B99 6.88 | 100/100 [100] B99 2.46 |

## Net control goodput at 99% (G99, bit/s), required cells

| Config | class | frame airtime (ms) | worst G99 | median G99 | cells with G99 = 0 |
|---|---|---|---|---|---|
| dcss-legacy-band | beacon (16 B) | 186.5 | 0.0 | 0.0 | 28/30 |
| dcss-legacy-band | ack (8 B) | 143.8 | 0.0 | 0.0 | 25/26 |
| dcss-legacy-band | capability (64 B) | 442.5 | 0.0 | 0.0 | 25/26 |
| dcss-in-band | beacon (16 B) | 186.5 | 0.0 | 0.0 | 22/30 |
| dcss-in-band | ack (8 B) | 143.8 | 0.0 | 0.0 | 20/26 |
| dcss-in-band | capability (64 B) | 442.5 | 0.0 | 0.0 | 21/26 |
| mfsk | beacon (16 B) | 1130.0 | 0.0 | 11.6 | 13/30 |
| mfsk | ack (8 B) | 890.0 | 0.0 | 6.5 | 12/26 |
| mfsk | capability (64 B) | 3170.0 | 0.0 | 0.4 | 13/26 |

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

Inventory available to the run: retained room tone 128 s unique from 16 arrays (tiled to 1 h when present); retained bulk OFDM recordings 107.1 min from 371 arrays. The hours each receiver processed are in the table above.

