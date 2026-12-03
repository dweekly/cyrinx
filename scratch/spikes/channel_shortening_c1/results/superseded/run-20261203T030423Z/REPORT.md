# Comparison 1 scored run

Run directory `run-20261203T030423Z`. Retained-replay evidence from recordings; not an over-the-air run.

**Legacy run:** these rows predate the verification mask, so the goodput tables below are padded block throughput (every verified block counted as 256 bytes), not delivered application bits. Superseded; kept as history.

## E1: pooled verified blocks, short-guard frames (guard under 85 ms)

| Session | Arm | Frames | Verified, clock-corrected receiver | Verified, released receiver |
|---|---|---:|---:|---:|
| S2-evening | A0 | 4 | 36/226 (15.9%) | 0/226 |
| S2-evening | A1 | 4 | 58/226 (25.7%) | 3/226 |
| S2-evening | A2 | 2 | 55/113 (48.7%) | 55/113 |
| S2-rotated | A0 | 20 | 6/1130 (0.5%) | 0/1130 |
| S2-rotated | A1 | 20 | 452/1130 (40.0%) | 9/1130 |
| S2-rotated | A2 | 10 | 428/565 (75.8%) | 54/565 |
| S3-a | A0 | 8 | 0/600 (0.0%) | 0/600 |
| S3-a | A1 | 8 | 0/600 (0.0%) | 0/600 |
| S3-a | A2 | 6 | 0/450 (0.0%) | 0/450 |
| S3-c | A0 | 8 | 0/600 (0.0%) | 0/600 |
| S3-c | A1 | 8 | 0/600 (0.0%) | 0/600 |
| S3-c | A2 | 6 | 223/450 (49.6%) | 221/450 |
| S3-d | A0 | 12 | 0/900 (0.0%) | 0/900 |
| S3-d | A1 | 12 | 0/900 (0.0%) | 0/900 |
| S3-d | A2 | 10 | 386/750 (51.5%) | 371/750 |
| all | A0 | 52 | 42/3456 (1.2%) | 0/3456 |
| all | A1 | 52 | 510/3456 (14.8%) | 12/3456 |
| all | A2 | 34 | 1092/2328 (46.9%) | 701/2328 |
| all, frames with an A2 result | A0 | 34 | 24/2328 (1.0%) | 0/2328 |
| all, frames with an A2 result | A1 | 34 | 284/2328 (12.2%) | 3/2328 |
| all, frames with an A2 result | A2 | 34 | 1092/2328 (46.9%) | 701/2328 |

A2 untested frames (no earlier frame in the capture): 18.

## Per frame

| Session | Frame | Guard | A0 | A1 | A2 | A2 age (s) | A2 shortening dB | A2 noise enh. dB | A1 fit SNR dB |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| S2-evening | `ladder-desk-evening-pass6-down-20261110T222230/16qam-full-g16-n4k#0/0` | 768 | 0/55 | 0 | untested | - | - | - | [10.37, 4.55] |
| S2-evening | `ladder-desk-evening-pass6-down-20261110T222230/16qam-full-g16-n4k#0/1` | 768 | 0/55 | 0 | 55 | 4.0 | 30.86 | -0.86 | [10.25, 4.45] |
| S2-evening | `ladder-desk-evening-pass6-down-20261110T222230/16qam-full-g21#0/0` | 1024 | 17/58 | 0 | untested | - | - | - | [8.36, 4.05] |
| S2-evening | `ladder-desk-evening-pass6-down-20261110T222230/16qam-full-g21#0/1` | 1024 | 19/58 | 58 | 0 | 4.2 | 14.58 | 0.64 | [11.99, 11.78] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#0/0` | 768 | 0/55 | 0 | untested | - | - | - | [17.28, 17.4] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#0/1` | 768 | 0/55 | 0 | 1 | 4.0 | 27.31 | -0.88 | [17.59, 17.6] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#1/0` | 768 | 0/55 | 0 | untested | - | - | - | [17.71, 17.51] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#1/1` | 768 | 0/55 | 0 | 0 | 4.0 | 30.08 | 0.19 | [17.52, 16.87] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#2/0` | 768 | 0/55 | 4 | untested | - | - | - | [17.72, 17.45] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#2/1` | 768 | 0/55 | 0 | 55 | 4.0 | 28.63 | -0.41 | [17.84, 17.69] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#3/0` | 768 | 0/55 | 0 | untested | - | - | - | [17.39, 17.29] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#3/1` | 768 | 0/55 | 0 | 54 | 4.0 | 28.3 | -0.91 | [17.56, 17.42] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#4/0` | 768 | 0/55 | 0 | untested | - | - | - | [17.48, 17.25] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#4/1` | 768 | 0/55 | 0 | 51 | 4.0 | 29.4 | -0.67 | [17.66, 17.45] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#0/0` | 1024 | 0/58 | 31 | untested | - | - | - | [11.68, 11.61] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#0/1` | 1024 | 3/58 | 51 | 55 | 4.2 | 27.22 | -0.77 | [12.06, 11.89] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#1/0` | 1024 | 0/58 | 54 | untested | - | - | - | [11.62, 11.39] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#1/1` | 1024 | 0/58 | 43 | 57 | 4.2 | 31.83 | -2.02 | [11.48, 11.2] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#2/0` | 1024 | 0/58 | 54 | untested | - | - | - | [11.68, 11.22] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#2/1` | 1024 | 0/58 | 51 | 58 | 4.2 | 32.0 | -0.53 | [11.49, 10.88] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#3/0` | 1024 | 1/58 | 52 | untested | - | - | - | [11.73, 11.42] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#3/1` | 1024 | 2/58 | 51 | 58 | 4.2 | 28.86 | -0.94 | [11.75, 11.4] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#4/0` | 1024 | 0/58 | 31 | untested | - | - | - | [11.8, 11.47] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#4/1` | 1024 | 0/58 | 30 | 39 | 4.2 | 28.69 | -0.31 | [11.84, 11.51] |
| S3-a | `scrambler-air-20261122-a/moto/0` | 240 | 0/75 | 0 | untested | - | - | - | [25.87] |
| S3-a | `scrambler-air-20261122-a/moto/2` | 240 | 0/75 | 0 | 0 | 7.0 | 19.1 | 2.59 | [25.96] |
| S3-a | `scrambler-air-20261122-a/moto/3` | 240 | 0/75 | 0 | 0 | 10.6 | 19.1 | 2.59 | [25.6] |
| S3-a | `scrambler-air-20261122-a/moto/5` | 240 | 0/75 | 0 | 0 | 17.6 | 19.1 | 2.59 | [25.47] |
| S3-a | `scrambler-air-20261122-a/pixel/0` | 240 | 0/75 | 0 | untested | - | - | - | [21.73, 23.48] |
| S3-a | `scrambler-air-20261122-a/pixel/2` | 240 | 0/75 | 0 | 0 | 7.1 | 28.1 | -0.77 | [25.2, 25.56] |
| S3-a | `scrambler-air-20261122-a/pixel/3` | 240 | 0/75 | 0 | 0 | 10.6 | 28.1 | -0.77 | [24.54, 24.88] |
| S3-a | `scrambler-air-20261122-a/pixel/5` | 240 | 0/75 | 0 | 0 | 17.6 | 28.1 | -0.77 | [24.19, 24.58] |
| S3-c | `scrambler-air-20261122-c/moto/0` | 768 | 0/75 | 0 | untested | - | - | - | [23.75] |
| S3-c | `scrambler-air-20261122-c/moto/2` | 768 | 0/75 | 0 | 0 | 8.5 | 18.41 | 2.66 | [24.03] |
| S3-c | `scrambler-air-20261122-c/moto/3` | 768 | 0/75 | 0 | 0 | 12.8 | 18.41 | 2.66 | [24.08] |
| S3-c | `scrambler-air-20261122-c/moto/5` | 768 | 0/75 | 0 | 0 | 21.3 | 18.41 | 2.66 | [24.0] |
| S3-c | `scrambler-air-20261122-c/pixel/0` | 768 | 0/75 | 0 | untested | - | - | - | [24.13, 22.81] |
| S3-c | `scrambler-air-20261122-c/pixel/2` | 768 | 0/75 | 0 | 75 | 8.5 | 28.53 | -0.76 | [24.53, 23.33] |
| S3-c | `scrambler-air-20261122-c/pixel/3` | 768 | 0/75 | 0 | 74 | 12.8 | 28.53 | -0.76 | [24.92, 23.54] |
| S3-c | `scrambler-air-20261122-c/pixel/5` | 768 | 0/75 | 0 | 74 | 21.3 | 28.53 | -0.76 | [24.61, 23.36] |
| S3-d | `scrambler-air-20261122-d/moto/0` | 768 | 0/75 | 0 | untested | - | - | - | [23.74] |
| S3-d | `scrambler-air-20261122-d/moto/1` | 768 | 0/75 | 0 | 3 | 4.3 | 18.84 | 2.57 | [25.12] |
| S3-d | `scrambler-air-20261122-d/moto/3` | 768 | 0/75 | 0 | 1 | 8.5 | 18.98 | 2.56 | [24.1] |
| S3-d | `scrambler-air-20261122-d/moto/4` | 768 | 0/75 | 0 | 2 | 12.7 | 18.98 | 2.56 | [24.16] |
| S3-d | `scrambler-air-20261122-d/moto/6` | 768 | 0/75 | 0 | 0 | 21.2 | 18.98 | 2.56 | [24.12] |
| S3-d | `scrambler-air-20261122-d/moto/7` | 768 | 0/75 | 0 | 7 | 4.3 | 18.83 | 2.49 | [24.22] |
| S3-d | `scrambler-air-20261122-d/pixel/0` | 768 | 0/75 | 0 | untested | - | - | - | [24.33, 22.59] |
| S3-d | `scrambler-air-20261122-d/pixel/1` | 768 | 0/75 | 0 | 75 | 4.3 | 27.94 | -0.76 | [25.11, 23.41] |
| S3-d | `scrambler-air-20261122-d/pixel/3` | 768 | 0/75 | 0 | 75 | 8.5 | 28.67 | -0.83 | [24.9, 23.26] |
| S3-d | `scrambler-air-20261122-d/pixel/4` | 768 | 0/75 | 0 | 75 | 12.8 | 28.67 | -0.83 | [24.97, 23.3] |
| S3-d | `scrambler-air-20261122-d/pixel/6` | 768 | 0/75 | 0 | 75 | 21.3 | 28.67 | -0.83 | [24.91, 23.15] |
| S3-d | `scrambler-air-20261122-d/pixel/7` | 768 | 0/75 | 0 | 73 | 4.3 | 28.01 | -0.9 | [24.97, 23.38] |

## E2: goodput against the long guard as recorded (kbit/s of frame airtime)

Delivered application bits (padding counts nothing) over frame airtime. A2 counts the probe's airtime once per K frames: K = 1 charges a full probe to each tested frame, which matches the S2 recordings (one probe, one tested frame) while S3 reused one probe for several frames; K = 8 is a projection no recording tested. A3 rows name the recording they come from and its microphones: S2-evening's A3 is `evening-repeat4` (microphone 0 only, about 30 min before the tested frames, same 16-QAM r1/2), the preregistered like-for-like arm; S2-rotated's A3 rows are other modulations, context only.

| Session | Arm / cell | Frames | Median | Minimum |
|---|---|---:|---:|---:|
| S2-evening | A0 16qam-full-g16-n4k | 2 | 0.00 | 0.00 |
| S2-evening | A1 16qam-full-g16-n4k | 2 | 0.00 | 0.00 |
| S2-evening | A2 (K=8) 16qam-full-g16-n4k | 1 | 26.52 | 26.52 |
| S2-evening | A2 (K=1) 16qam-full-g16-n4k | 1 | 14.92 | 14.92 |
| S2-evening | A0 16qam-full-g21 | 2 | 9.29 | 8.77 |
| S2-evening | A1 16qam-full-g21 | 2 | 14.97 | 0.00 |
| S2-evening | A2 (K=8) 16qam-full-g21 | 1 | 0.00 | 0.00 |
| S2-evening | A2 (K=1) 16qam-full-g21 | 1 | 0.00 | 0.00 |
| S2-evening | A3 16qam-full-g171-n16k, `evening-repeat4-down-20261110T215057`, 1 mic, like-for-like (preregistered) (384/390 blocks) | 10 | 18.91 | 17.45 |
| S2-rotated | A0 16qam-full-g16-n4k | 10 | 0.00 | 0.00 |
| S2-rotated | A1 16qam-full-g16-n4k | 10 | 0.00 | 0.00 |
| S2-rotated | A2 (K=8) 16qam-full-g16-n4k | 5 | 24.59 | 0.00 |
| S2-rotated | A2 (K=1) 16qam-full-g16-n4k | 5 | 13.83 | 0.00 |
| S2-rotated | A0 16qam-full-g21 | 10 | 0.00 | 0.00 |
| S2-rotated | A1 16qam-full-g21 | 10 | 26.32 | 15.48 |
| S2-rotated | A2 (K=8) 16qam-full-g21 | 5 | 26.15 | 17.89 |
| S2-rotated | A2 (K=1) 16qam-full-g21 | 5 | 14.71 | 10.06 |
| S2-rotated | A3 256qam-full-g171-n16k, `rotated-repeat6-down-20261111T102846`, 2 mic, context only (15/780 blocks) | 10 | 0.00 | 0.00 |
| S2-rotated | A3 256qam-r23-full-g171-n16k, `rotated-repeat6-down-20261111T102846`, 2 mic, context only (0/1040 blocks) | 10 | 0.00 | 0.00 |
| S2-rotated | A3 256qam-r34-full-g171-n16k, `rotated-repeat6-down-20261111T102846`, 2 mic, context only (0/1170 blocks) | 10 | 0.00 | 0.00 |
| S2-rotated | A3 64qam-r34-full-g171-n16k, `rotated-repeat6-down-20261111T102846`, 2 mic, context only (119/870 blocks) | 10 | 0.00 | 0.00 |
| S3-a | A0 profile7:dense-0 | 2 | 0.00 | 0.00 |
| S3-a | A1 profile7:dense-0 | 2 | 0.00 | 0.00 |
| S3-a | A0 profile7:dense-1 | 2 | 0.00 | 0.00 |
| S3-a | A1 profile7:dense-1 | 2 | 0.00 | 0.00 |
| S3-a | A2 (K=8) profile7:dense-1 | 2 | 0.00 | 0.00 |
| S3-a | A2 (K=1) profile7:dense-1 | 2 | 0.00 | 0.00 |
| S3-a | A0 profile7:record-A | 2 | 0.00 | 0.00 |
| S3-a | A1 profile7:record-A | 2 | 0.00 | 0.00 |
| S3-a | A2 (K=8) profile7:record-A | 2 | 0.00 | 0.00 |
| S3-a | A2 (K=1) profile7:record-A | 2 | 0.00 | 0.00 |
| S3-a | A0 profile7:record-B | 2 | 0.00 | 0.00 |
| S3-a | A1 profile7:record-B | 2 | 0.00 | 0.00 |
| S3-a | A2 (K=8) profile7:record-B | 2 | 0.00 | 0.00 |
| S3-a | A2 (K=1) profile7:record-B | 2 | 0.00 | 0.00 |
| S3-c | A0 profile6:dense-0 | 2 | 0.00 | 0.00 |
| S3-c | A1 profile6:dense-0 | 2 | 0.00 | 0.00 |
| S3-c | A0 profile6:dense-1 | 2 | 0.00 | 0.00 |
| S3-c | A1 profile6:dense-1 | 2 | 0.00 | 0.00 |
| S3-c | A2 (K=8) profile6:dense-1 | 2 | 16.84 | 0.00 |
| S3-c | A2 (K=1) profile6:dense-1 | 2 | 9.47 | 0.00 |
| S3-c | A0 profile6:record-A | 2 | 0.00 | 0.00 |
| S3-c | A1 profile6:record-A | 2 | 0.00 | 0.00 |
| S3-c | A2 (K=8) profile6:record-A | 2 | 17.07 | 0.00 |
| S3-c | A2 (K=1) profile6:record-A | 2 | 9.60 | 0.00 |
| S3-c | A0 profile6:record-B | 2 | 0.00 | 0.00 |
| S3-c | A1 profile6:record-B | 2 | 0.00 | 0.00 |
| S3-c | A2 (K=8) profile6:record-B | 2 | 16.84 | 0.00 |
| S3-c | A2 (K=1) profile6:record-B | 2 | 9.47 | 0.00 |
| S3-d | A0 profile1:dense-2 | 2 | 0.00 | 0.00 |
| S3-d | A1 profile1:dense-2 | 2 | 0.00 | 0.00 |
| S3-d | A2 (K=8) profile1:dense-2 | 2 | 17.75 | 1.37 |
| S3-d | A2 (K=1) profile1:dense-2 | 2 | 9.98 | 0.77 |
| S3-d | A0 profile1:dense-3 | 2 | 0.00 | 0.00 |
| S3-d | A1 profile1:dense-3 | 2 | 0.00 | 0.00 |
| S3-d | A2 (K=8) profile1:dense-3 | 2 | 17.07 | 0.00 |
| S3-d | A2 (K=1) profile1:dense-3 | 2 | 9.60 | 0.00 |
| S3-d | A0 profile6:dense-0 | 2 | 0.00 | 0.00 |
| S3-d | A1 profile6:dense-0 | 2 | 0.00 | 0.00 |
| S3-d | A0 profile6:dense-1 | 2 | 0.00 | 0.00 |
| S3-d | A1 profile6:dense-1 | 2 | 0.00 | 0.00 |
| S3-d | A2 (K=8) profile6:dense-1 | 2 | 18.20 | 3.19 |
| S3-d | A2 (K=1) profile6:dense-1 | 2 | 10.24 | 1.79 |
| S3-d | A0 profile6:record-A | 2 | 0.00 | 0.00 |
| S3-d | A1 profile6:record-A | 2 | 0.00 | 0.00 |
| S3-d | A2 (K=8) profile6:record-A | 2 | 17.29 | 0.46 |
| S3-d | A2 (K=1) profile6:record-A | 2 | 9.73 | 0.26 |
| S3-d | A0 profile6:record-B | 2 | 0.00 | 0.00 |
| S3-d | A1 profile6:record-B | 2 | 0.00 | 0.00 |
| S3-d | A2 (K=8) profile6:record-B | 2 | 17.52 | 0.91 |
| S3-d | A2 (K=1) profile6:record-B | 2 | 9.86 | 0.51 |

S3 long-guard arm, quoted: {'source': 'docs/research/receiver-tracking-and-acoustic-acks-2026-11-22.md, Paired sparse-record broadcast', 'archive': 'sparse-air-20261122-a', 'note': 'dense controls 38/38 on each phone, QPSK r1/2, 16,384-point FFT, 8,192-sample guard, 4.224 s frames, research receiver; quoted, not re-decoded'}

## A2 sensitivity (one factor at a time from the primary; S1 and S2)

| Factor | Value | Verified | Blocks | Median shortening dB | Median noise enh. dB |
|---|---|---:|---:|---:|---:|
| primary | - | 483 | 678 | 28.8 | -0.7 |
| filt_len | 1024 | 0 | 678 | 1.5 | -1.2 |
| filt_len | 16384 | 444 | 678 | 18.2 | -1.0 |
| filt_len | 4096 | 26 | 678 | 8.7 | -2.0 |
| lam | 0.001 | 481 | 678 | 30.8 | -0.3 |
| lam | 0.1 | 477 | 678 | 18.9 | -2.0 |
| ridge | 0.003 | 486 | 678 | 29.4 | -0.7 |
| tail | 4800 | 271 | 678 | 29.4 | -0.6 |
| target_len | 1 | 566 | 678 | 13.2 | 1.5 |
| target_len | 728 | 55 | 330 | 31.2 | -1.4 |
| target_len | 984 | 5 | 348 | 31.9 | -1.7 |

## A2 by age of the probe (microphone 0 only)

A probe whose band differs from the tested frame's (an 8 to 23 kHz probe for a 0.3 to 23 kHz frame) removes the frame's other carriers whatever the room does; those pairs are listed apart.

| Probe relation | Band | Route | Distinct test frames | Probe-frame pairs | Verified | Blocks | Recovery |
|---|---|---|---:|---:|---:|---:|---:|
| afternoon 2.5 ft to evening session | unknown | mac>pixel | 4 | 8 | 0 | 452 | 0.0% |
| afternoon 2.5 ft to rotated session | unknown | mac>pixel | 20 | 40 | 0 | 2260 | 0.0% |
| invalid probe (fit below 3 dB: waveform not rebuilt), afternoon 2.5 ft to evening session | unknown | mac>pixel | 4 | 16 | 0 | 904 | 0.0% |
| invalid probe (fit below 3 dB: waveform not rebuilt), afternoon 2.5 ft to rotated session | unknown | mac>pixel | 20 | 80 | 0 | 4520 | 0.0% |
| invalid probe (fit below 3 dB: waveform not rebuilt), earlier session, 2 to 30 min | unknown | mac>pixel | 4 | 4 | 0 | 226 | 0.0% |
| invalid probe (fit below 3 dB: waveform not rebuilt), earlier session, 30 min to 6 h | unknown | mac>pixel | 4 | 8 | 0 | 452 | 0.0% |
| invalid probe (fit below 3 dB: waveform not rebuilt), evening to rotated (pose change, about 12 h) | unknown | mac>pixel | 20 | 100 | 0 | 5650 | 0.0% |
| invalid probe (fit below 3 dB: waveform not rebuilt), same capture (about 4 s) | unknown | mac>pixel | 1 | 1 | 0 | 58 | 0.0% |
| invalid probe (fit below 3 dB: waveform not rebuilt), same session, earlier capture (minutes) | unknown | mac>pixel | 12 | 12 | 0 | 678 | 0.0% |
| same capture (about 4 s) | unknown | mac>pixel | 11 | 11 | 225 | 620 | 36.3% |

## Excluded sessions

- S1-down: [['ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g43#0/1', 0.96], ['ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g85#0/1', 0.6], ['ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g171#0/0', 2.56], ['ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g171#0/1', 0.71]]
- S1-up: [['ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g43#0/1', 1.64], ['ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g85#0/0', 2.59], ['ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g85#0/1', 1.13], ['ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g171#0/0', 1.98], ['ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g171#0/1', 0.89]]

## Integrity checks

```
{
 "S1-down": [
  [
   "ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g43#0/1",
   0.96
  ],
  [
   "ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g85#0/1",
   0.6
  ],
  [
   "ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g171#0/0",
   2.56
  ],
  [
   "ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g171#0/1",
   0.71
  ]
 ],
 "S1-up": [
  [
   "ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g43#0/1",
   1.64
  ],
  [
   "ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g85#0/0",
   2.59
  ],
  [
   "ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g85#0/1",
   1.13
  ],
  [
   "ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g171#0/0",
   1.98
  ],
  [
   "ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g171#0/1",
   0.89
  ]
 ],
 "S2-evening": "ok",
 "S2-rotated": "ok",
 "S3-a": "transmission SHA-256 matched (corpus.screen_frames)",
 "S3-c": "transmission SHA-256 matched (corpus.screen_frames)",
 "S3-d": "transmission SHA-256 matched (corpus.screen_frames)"
}
```
