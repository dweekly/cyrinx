# Comparison 1 scored run

Run directory `run-20261203T063017Z`. Retained-replay evidence from recordings; not an over-the-air run.

## E1: pooled verified blocks, short-guard frames (guard under 85 ms)

| Session | Arm | Frames | Verified, clock-corrected receiver | Verified, released receiver |
|---|---|---:|---:|---:|
| S2-evening | A0 | 4 | 36/226 (15.9%) | 0/226 |
| S2-evening | A1 | 4 | 58/226 (25.7%) | 22/226 |
| S2-evening | A2 | 2 | 113/113 (100.0%) | 111/113 |
| S2-rotated | A0 | 20 | 6/1130 (0.5%) | 0/1130 |
| S2-rotated | A1 | 20 | 476/1130 (42.1%) | 3/1130 |
| S2-rotated | A2 | 10 | 428/565 (75.8%) | 54/565 |
| S3-a | A0 | 8 | 0/600 (0.0%) | 0/600 |
| S3-a | A1 | 8 | 0/600 (0.0%) | 0/600 |
| S3-a | A2 | 6 | 0/450 (0.0%) | 0/450 |
| S3-c | A0 | 8 | 0/600 (0.0%) | 0/600 |
| S3-c | A1 | 8 | 0/600 (0.0%) | 0/600 |
| S3-c | A2 | 6 | 224/450 (49.8%) | 221/450 |
| S3-d | A0 | 12 | 0/900 (0.0%) | 0/900 |
| S3-d | A1 | 12 | 0/900 (0.0%) | 0/900 |
| S3-d | A2 | 10 | 384/750 (51.2%) | 370/750 |
| all | A0 | 52 | 42/3456 (1.2%) | 0/3456 |
| all | A1 | 52 | 534/3456 (15.5%) | 25/3456 |
| all | A2 | 34 | 1149/2328 (49.4%) | 756/2328 |
| all, frames with an A2 result | A0 | 34 | 24/2328 (1.0%) | 0/2328 |
| all, frames with an A2 result | A1 | 34 | 318/2328 (13.7%) | 22/2328 |
| all, frames with an A2 result | A2 | 34 | 1149/2328 (49.4%) | 756/2328 |

A2 untested frames (no earlier frame in the capture): 18.

## Per frame

| Session | Frame | Guard | A0 | A1 | A2 | A2 age (s) | A2 shortening dB | A2 noise enh. dB | A1 fit SNR dB |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| S2-evening | `ladder-desk-evening-pass6-down-20261110T222230/16qam-full-g16-n4k#0/0` | 768 | 0/55 | 0 | untested | - | - | - | [10.61, 4.6] |
| S2-evening | `ladder-desk-evening-pass6-down-20261110T222230/16qam-full-g16-n4k#0/1` | 768 | 0/55 | 0 | 55 | 4.0 | 30.83 | -0.8 | [10.46, 4.49] |
| S2-evening | `ladder-desk-evening-pass6-down-20261110T222230/16qam-full-g21#0/0` | 1024 | 17/58 | 0 | untested | - | - | - | [8.94, 4.2] |
| S2-evening | `ladder-desk-evening-pass6-down-20261110T222230/16qam-full-g21#0/1` | 1024 | 19/58 | 58 | 58 | 4.2 | 30.62 | -0.92 | [13.43, 13.18] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#0/0` | 768 | 0/55 | 1 | untested | - | - | - | [19.84, 20.2] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#0/1` | 768 | 0/55 | 0 | 1 | 4.0 | 27.31 | -0.88 | [20.2, 20.57] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#1/0` | 768 | 0/55 | 0 | untested | - | - | - | [20.45, 20.49] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#1/1` | 768 | 0/55 | 32 | 0 | 4.0 | 30.08 | 0.19 | [20.4, 20.2] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#2/0` | 768 | 0/55 | 0 | untested | - | - | - | [20.18, 20.36] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#2/1` | 768 | 0/55 | 31 | 55 | 4.0 | 28.65 | -0.4 | [20.48, 20.57] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#3/0` | 768 | 0/55 | 0 | untested | - | - | - | [19.95, 19.9] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#3/1` | 768 | 0/55 | 1 | 54 | 4.0 | 28.3 | -0.89 | [20.27, 20.14] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#4/0` | 768 | 0/55 | 8 | untested | - | - | - | [20.0, 19.76] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g16-n4k#4/1` | 768 | 0/55 | 4 | 51 | 4.0 | 29.4 | -0.67 | [20.35, 20.1] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#0/0` | 1024 | 0/58 | 31 | untested | - | - | - | [12.98, 12.93] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#0/1` | 1024 | 3/58 | 43 | 55 | 4.2 | 27.22 | -0.77 | [13.46, 13.23] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#1/0` | 1024 | 0/58 | 51 | untested | - | - | - | [13.1, 12.76] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#1/1` | 1024 | 0/58 | 45 | 57 | 4.2 | 31.83 | -2.02 | [12.93, 12.64] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#2/0` | 1024 | 0/58 | 54 | untested | - | - | - | [13.14, 12.56] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#2/1` | 1024 | 0/58 | 38 | 58 | 4.2 | 32.01 | -0.53 | [13.02, 12.33] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#3/0` | 1024 | 1/58 | 52 | untested | - | - | - | [13.13, 12.82] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#3/1` | 1024 | 2/58 | 49 | 58 | 4.2 | 28.86 | -0.94 | [13.19, 12.81] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#4/0` | 1024 | 0/58 | 19 | untested | - | - | - | [13.17, 12.8] |
| S2-rotated | `ladder-desk-rotated-repeat6-down-20261111T102846/16qam-full-g21#4/1` | 1024 | 0/58 | 17 | 39 | 4.2 | 28.7 | -0.31 | [13.25, 12.88] |
| S3-a | `scrambler-air-20261122-a/moto/0` | 240 | 0/75 | 0 | untested | - | - | - | [28.6] |
| S3-a | `scrambler-air-20261122-a/moto/2` | 240 | 0/75 | 0 | 0 | 7.0 | 19.1 | 2.6 | [29.18] |
| S3-a | `scrambler-air-20261122-a/moto/3` | 240 | 0/75 | 0 | 0 | 10.6 | 19.11 | 2.59 | [28.63] |
| S3-a | `scrambler-air-20261122-a/moto/5` | 240 | 0/75 | 0 | 0 | 17.6 | 19.1 | 2.59 | [28.31] |
| S3-a | `scrambler-air-20261122-a/pixel/0` | 240 | 0/75 | 0 | untested | - | - | - | [22.29, 25.44] |
| S3-a | `scrambler-air-20261122-a/pixel/2` | 240 | 0/75 | 0 | 0 | 7.1 | 28.12 | -0.8 | [28.98, 30.48] |
| S3-a | `scrambler-air-20261122-a/pixel/3` | 240 | 0/75 | 0 | 0 | 10.6 | 28.12 | -0.8 | [27.15, 29.55] |
| S3-a | `scrambler-air-20261122-a/pixel/5` | 240 | 0/75 | 0 | 0 | 17.6 | 28.1 | -0.77 | [26.39, 28.77] |
| S3-c | `scrambler-air-20261122-c/moto/0` | 768 | 0/75 | 0 | untested | - | - | - | [34.54] |
| S3-c | `scrambler-air-20261122-c/moto/2` | 768 | 0/75 | 0 | 0 | 8.5 | 18.37 | 2.65 | [34.49] |
| S3-c | `scrambler-air-20261122-c/moto/3` | 768 | 0/75 | 0 | 0 | 12.8 | 18.37 | 2.65 | [34.42] |
| S3-c | `scrambler-air-20261122-c/moto/5` | 768 | 0/75 | 0 | 0 | 21.3 | 18.41 | 2.66 | [34.74] |
| S3-c | `scrambler-air-20261122-c/pixel/0` | 768 | 0/75 | 0 | untested | - | - | - | [34.36, 36.09] |
| S3-c | `scrambler-air-20261122-c/pixel/2` | 768 | 0/75 | 0 | 75 | 8.5 | 28.54 | -0.86 | [33.38, 35.63] |
| S3-c | `scrambler-air-20261122-c/pixel/3` | 768 | 0/75 | 0 | 75 | 12.8 | 28.54 | -0.85 | [33.94, 35.08] |
| S3-c | `scrambler-air-20261122-c/pixel/5` | 768 | 0/75 | 0 | 74 | 21.3 | 28.53 | -0.77 | [32.92, 34.91] |
| S3-d | `scrambler-air-20261122-d/moto/0` | 768 | 0/75 | 0 | untested | - | - | - | [34.46] |
| S3-d | `scrambler-air-20261122-d/moto/1` | 768 | 0/75 | 0 | 2 | 4.3 | 18.86 | 2.57 | [34.31] |
| S3-d | `scrambler-air-20261122-d/moto/3` | 768 | 0/75 | 0 | 0 | 8.5 | 19.0 | 2.56 | [34.33] |
| S3-d | `scrambler-air-20261122-d/moto/4` | 768 | 0/75 | 0 | 2 | 12.7 | 19.0 | 2.56 | [34.12] |
| S3-d | `scrambler-air-20261122-d/moto/6` | 768 | 0/75 | 0 | 0 | 21.2 | 18.99 | 2.56 | [34.54] |
| S3-d | `scrambler-air-20261122-d/moto/7` | 768 | 0/75 | 0 | 7 | 4.3 | 18.83 | 2.49 | [34.28] |
| S3-d | `scrambler-air-20261122-d/pixel/0` | 768 | 0/75 | 0 | untested | - | - | - | [33.79, 36.25] |
| S3-d | `scrambler-air-20261122-d/pixel/1` | 768 | 0/75 | 0 | 75 | 4.3 | 28.0 | -0.73 | [33.21, 35.25] |
| S3-d | `scrambler-air-20261122-d/pixel/3` | 768 | 0/75 | 0 | 75 | 8.5 | 28.67 | -0.78 | [33.89, 35.87] |
| S3-d | `scrambler-air-20261122-d/pixel/4` | 768 | 0/75 | 0 | 75 | 12.8 | 28.67 | -0.77 | [33.45, 35.41] |
| S3-d | `scrambler-air-20261122-d/pixel/6` | 768 | 0/75 | 0 | 75 | 21.3 | 28.67 | -0.81 | [33.91, 35.57] |
| S3-d | `scrambler-air-20261122-d/pixel/7` | 768 | 0/75 | 0 | 73 | 4.3 | 28.01 | -0.9 | [32.47, 34.81] |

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
| S2-evening | A2 (K=8) 16qam-full-g21 | 1 | 26.61 | 26.61 |
| S2-evening | A2 (K=1) 16qam-full-g21 | 1 | 14.97 | 14.97 |
| S2-evening | A3 16qam-full-g171-n16k, `evening-repeat4-down-20261110T215057`, 1 mic, like-for-like (preregistered) (384/390 blocks) | 10 | 18.91 | 17.45 |
| S2-rotated | A0 16qam-full-g16-n4k | 10 | 0.00 | 0.00 |
| S2-rotated | A1 16qam-full-g16-n4k | 10 | 0.54 | 0.00 |
| S2-rotated | A2 (K=8) 16qam-full-g16-n4k | 5 | 24.59 | 0.00 |
| S2-rotated | A2 (K=1) 16qam-full-g16-n4k | 5 | 13.83 | 0.00 |
| S2-rotated | A0 16qam-full-g21 | 10 | 0.00 | 0.00 |
| S2-rotated | A1 16qam-full-g21 | 10 | 22.71 | 8.77 |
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
| S3-c | A2 (K=8) profile6:record-A | 2 | 0.11 | 0.00 |
| S3-c | A2 (K=1) profile6:record-A | 2 | 0.06 | 0.00 |
| S3-c | A0 profile6:record-B | 2 | 0.00 | 0.00 |
| S3-c | A1 profile6:record-B | 2 | 0.00 | 0.00 |
| S3-c | A2 (K=8) profile6:record-B | 2 | 0.11 | 0.00 |
| S3-c | A2 (K=1) profile6:record-B | 2 | 0.06 | 0.00 |
| S3-d | A0 profile1:dense-2 | 2 | 0.00 | 0.00 |
| S3-d | A1 profile1:dense-2 | 2 | 0.00 | 0.00 |
| S3-d | A2 (K=8) profile1:dense-2 | 2 | 17.52 | 0.91 |
| S3-d | A2 (K=1) profile1:dense-2 | 2 | 9.86 | 0.51 |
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
| S3-d | A2 (K=8) profile6:record-A | 2 | 0.11 | 0.00 |
| S3-d | A2 (K=1) profile6:record-A | 2 | 0.06 | 0.00 |
| S3-d | A0 profile6:record-B | 2 | 0.00 | 0.00 |
| S3-d | A1 profile6:record-B | 2 | 0.00 | 0.00 |
| S3-d | A2 (K=8) profile6:record-B | 2 | 0.11 | 0.00 |
| S3-d | A2 (K=1) profile6:record-B | 2 | 0.06 | 0.00 |

S3 long-guard arm, quoted: {'source': 'docs/research/receiver-tracking-and-acoustic-acks-2026-11-22.md, Paired sparse-record broadcast', 'archive': 'sparse-air-20261122-a', 'note': 'dense controls 38/38 on each phone, QPSK r1/2, 16,384-point FFT, 8,192-sample guard, 4.224 s frames, research receiver; quoted, not re-decoded'}

## A2 sensitivity (one factor at a time from the primary; S1 and S2)

| Factor | Value | Verified | Blocks | Median shortening dB | Median noise enh. dB |
|---|---|---:|---:|---:|---:|
| primary | - | 541 | 678 | 29.1 | -0.8 |
| filt_len | 1024 | 0 | 678 | 1.6 | -1.2 |
| filt_len | 16384 | 502 | 678 | 18.3 | -1.0 |
| filt_len | 4096 | 78 | 678 | 8.7 | -2.0 |
| lam | 0.001 | 539 | 678 | 31.4 | -0.4 |
| lam | 0.1 | 535 | 678 | 19.1 | -2.0 |
| ridge | 0.003 | 544 | 678 | 29.6 | -0.8 |
| tail | 4800 | 329 | 678 | 29.8 | -0.6 |
| target_len | 1 | 624 | 678 | 13.2 | 1.5 |
| target_len | 728 | 55 | 330 | 31.2 | -1.4 |
| target_len | 984 | 63 | 348 | 32.2 | -2.0 |

## A2 by age of the probe (microphone 0 only)

A probe whose band differs from the tested frame's (an 8 to 23 kHz probe for a 0.3 to 23 kHz frame) removes the frame's other carriers whatever the room does; those pairs are listed apart.

| Probe relation | Band | Route | Distinct test frames | Probe-frame pairs | Verified | Blocks | Recovery |
|---|---|---|---:|---:|---:|---:|---:|
| afternoon 2.5 ft to evening session | probe narrower | mac>pixel | 4 | 4 | 0 | 226 | 0.0% |
| afternoon 2.5 ft to evening session | same | mac>pixel | 4 | 36 | 0 | 2034 | 0.0% |
| afternoon 2.5 ft to rotated session | probe narrower | mac>pixel | 20 | 20 | 0 | 1130 | 0.0% |
| afternoon 2.5 ft to rotated session | same | mac>pixel | 20 | 180 | 0 | 10170 | 0.0% |
| earlier session, 2 to 30 min | same | mac>pixel | 4 | 4 | 0 | 226 | 0.0% |
| earlier session, 30 min to 6 h | same | mac>pixel | 4 | 8 | 0 | 452 | 0.0% |
| evening to rotated (pose change, about 12 h) | same | mac>pixel | 20 | 100 | 0 | 5650 | 0.0% |
| invalid probe (fit below 3 dB: waveform not rebuilt), afternoon 2.5 ft to evening session | same | mac>pixel | 4 | 4 | 0 | 226 | 0.0% |
| invalid probe (fit below 3 dB: waveform not rebuilt), afternoon 2.5 ft to rotated session | same | mac>pixel | 20 | 20 | 0 | 1130 | 0.0% |
| same capture (about 4 s) | same | mac>pixel | 12 | 12 | 283 | 678 | 41.7% |
| same session, earlier capture (minutes) | same | mac>pixel | 24 | 24 | 76 | 1356 | 5.6% |

## Excluded sessions

- S1-down: [['ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g43#0/1', 1.03], ['ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g85#0/1', 0.63], ['ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g171#0/0', 2.72], ['ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g171#0/1', 0.69]]
- S1-up: [['ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g43#0/1', 2.01], ['ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g85#0/0', 2.91], ['ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g85#0/1', 1.21], ['ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g171#0/0', 2.04], ['ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g171#0/1', 0.98]]

## Integrity checks

```
{
 "S1-down": [
  [
   "ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g43#0/1",
   1.03
  ],
  [
   "ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g85#0/1",
   0.63
  ],
  [
   "ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g171#0/0",
   2.72
  ],
  [
   "ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044/qpsk-full-g171#0/1",
   0.69
  ]
 ],
 "S1-up": [
  [
   "ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g43#0/1",
   2.01
  ],
  [
   "ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g85#0/0",
   2.91
  ],
  [
   "ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g85#0/1",
   1.21
  ],
  [
   "ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g171#0/0",
   2.04
  ],
  [
   "ladder-desk-2p5ft-chirpguard341ms-up-20261110T175242/qpsk-full-g171#0/1",
   0.98
  ]
 ],
 "S2-evening": "ok",
 "S2-rotated": "ok",
 "S3-a": "transmission SHA-256 matched (corpus.screen_frames)",
 "S3-c": "transmission SHA-256 matched (corpus.screen_frames)",
 "S3-d": "transmission SHA-256 matched (corpus.screen_frames)",
 "probe sources excluded": [
  {
   "stem": "ladder-desk-2p5ft-amp0.125-down-20261110T184346",
   "frame": "ladder-desk-2p5ft-amp0.125-down-20261110T184346/16qam-full-g171-n16k#0/0",
   "fit_snr_db": 2.97
  },
  {
   "stem": "ladder-desk-evening-speakers-down-20261110T231118",
   "reason": "Mac speaker arrangement varied (left, right, delayed)"
  },
  {
   "stem": "ladder-desk-evening-speakers2-down-20261110T233205",
   "reason": "Mac speaker arrangement varied (right, both)"
  }
 ]
}
```
