# Comparison 2 run `score-20261203T045454Z` (score split)

Simulated: every message passed through a measured impulse response with retained room tone and a clock offset. Not an over-the-air result.

## Delivery per message, by link (delivered / trials)

| Candidate | Size | Airtime s | moto20-m2p 0 dB | moto20-m2p 10 dB | moto20-p2m 0 dB | moto20-p2m 10 dB | pixel63-m2p 0 dB | pixel63-m2p 10 dB | pixel63-p2m 0 dB | pixel63-p2m 10 dB | Wrong payloads |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| compact-ofdm | 16 | 0.64/0.64 | 300/300 | 300/300 | 300/300 | 300/300 | 300/300 | 300/300 | 300/300 | 300/300 | 0 |
| compact-ofdm | 64 | 0.81/0.81 | 300/300 | 300/300 | 300/300 | 300/300 | 300/300 | 300/300 | 300/300 | 300/300 | 0 |
| mfsk-s240 | 16 | 2.09/2.09 | 300/300 | 300/300 | 239/300 | 251/300 | 300/300 | 300/300 | 285/300 | 284/300 | 0 |
| mfsk-s240 | 64 | 6.17/6.17 | 300/300 | 300/300 | 171/300 | 178/300 | 300/300 | 300/300 | 273/300 | 275/300 | 0 |
| mfsk-s360 | 16 | 3.05/3.05 | 300/300 | 300/300 | 251/300 | 259/300 | 300/300 | 300/300 | 287/300 | 286/300 | 0 |
| mfsk-s360 | 64 | 9.17/9.17 | 300/300 | 300/300 | 191/300 | 184/300 | 300/300 | 299/300 | 269/300 | 273/300 | 0 |
| hopped-mfsk | 16 | 1.07/1.07 | 300/300 | 300/300 | 291/300 | 293/300 | 299/300 | 296/300 | 102/300 | 116/300 | 0 |
| hopped-mfsk | 64 | 3.11/3.11 | 300/300 | 300/300 | 275/300 | 286/300 | 295/300 | 295/300 | 8/300 | 5/300 | 0 |
| frame-bearer | 16 | 3.97/4.22 | 300/300 | 300/300 | 300/300 | 300/300 | 0/300 | 0/300 | 300/300 | 300/300 | 0 |
| frame-bearer | 64 | 3.97/4.22 | 300/300 | 300/300 | 300/300 | 300/300 | 0/300 | 0/300 | 300/300 | 300/300 | 0 |

Airtime is m2p/p2m where they differ (frame bearer: profile 12 / profile 14).

## Transactions (observed sequences of fresh trials)

Each transmission also costs 0.65 s (live link lead-in, tail and turn guard). Up to 150 sequences per cell. Primary endpoint: completed within 10 s, with the Wilson 95% interval on the observed fraction.

| Candidate | Transaction | Session | Initiator | Att dB | Round s | Sequences | Median s | p90 s | within 5 s | within 10 s | within 20 s | Wilson 95% (primary) |
|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| compact-ofdm | beacon-reply | moto20 | mac | 0 | 2.58 | 150 | 2.58 | 2.58 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| compact-ofdm | beacon-reply | moto20 | mac | 10 | 2.58 | 150 | 2.58 | 2.58 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| compact-ofdm | beacon-reply | moto20 | phone | 0 | 2.58 | 150 | 2.58 | 2.58 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| compact-ofdm | beacon-reply | moto20 | phone | 10 | 2.58 | 150 | 2.58 | 2.58 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| compact-ofdm | beacon-reply | pixel63 | mac | 0 | 2.58 | 150 | 2.58 | 2.58 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| compact-ofdm | beacon-reply | pixel63 | mac | 10 | 2.58 | 150 | 2.58 | 2.58 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| compact-ofdm | beacon-reply | pixel63 | phone | 0 | 2.58 | 150 | 2.58 | 2.58 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| compact-ofdm | beacon-reply | pixel63 | phone | 10 | 2.58 | 150 | 2.58 | 2.58 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| compact-ofdm | grant-receipt | moto20 | mac | 0 | 2.75 | 150 | 2.75 | 2.75 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| compact-ofdm | grant-receipt | moto20 | mac | 10 | 2.75 | 150 | 2.75 | 2.75 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| compact-ofdm | grant-receipt | moto20 | phone | 0 | 2.75 | 150 | 2.75 | 2.75 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| compact-ofdm | grant-receipt | moto20 | phone | 10 | 2.75 | 150 | 2.75 | 2.75 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| compact-ofdm | grant-receipt | pixel63 | mac | 0 | 2.75 | 150 | 2.75 | 2.75 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| compact-ofdm | grant-receipt | pixel63 | mac | 10 | 2.75 | 150 | 2.75 | 2.75 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| compact-ofdm | grant-receipt | pixel63 | phone | 0 | 2.75 | 150 | 2.75 | 2.75 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| compact-ofdm | grant-receipt | pixel63 | phone | 10 | 2.75 | 150 | 2.75 | 2.75 | 150/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| mfsk-s240 | beacon-reply | moto20 | mac | 0 | 5.48 | 150 | 5.48 | 10.96 | 0/150 | 121/150 | 148/150 | 0.736 to 0.862 |
| mfsk-s240 | beacon-reply | moto20 | mac | 10 | 5.48 | 150 | 5.48 | 10.96 | 0/150 | 128/150 | 149/150 | 0.788 to 0.901 |
| mfsk-s240 | beacon-reply | moto20 | phone | 0 | 5.48 | 150 | 5.48 | 10.96 | 0/150 | 121/150 | 148/150 | 0.736 to 0.862 |
| mfsk-s240 | beacon-reply | moto20 | phone | 10 | 5.48 | 150 | 5.48 | 10.96 | 0/150 | 128/150 | 149/150 | 0.788 to 0.901 |
| mfsk-s240 | beacon-reply | pixel63 | mac | 0 | 5.48 | 150 | 5.48 | 5.48 | 0/150 | 139/150 | 150/150 | 0.873 to 0.959 |
| mfsk-s240 | beacon-reply | pixel63 | mac | 10 | 5.48 | 150 | 5.48 | 5.48 | 0/150 | 147/150 | 150/150 | 0.943 to 0.993 |
| mfsk-s240 | beacon-reply | pixel63 | phone | 0 | 5.48 | 150 | 5.48 | 5.48 | 0/150 | 139/150 | 150/150 | 0.873 to 0.959 |
| mfsk-s240 | beacon-reply | pixel63 | phone | 10 | 5.48 | 150 | 5.48 | 5.48 | 0/150 | 147/150 | 150/150 | 0.943 to 0.993 |
| mfsk-s240 | grant-receipt | moto20 | mac | 0 | 9.56 | 150 | 9.56 | >20 | 0/150 | 91/150 | 122/150 | 0.527 to 0.681 |
| mfsk-s240 | grant-receipt | moto20 | mac | 10 | 9.56 | 150 | 9.56 | >20 | 0/150 | 89/150 | 130/150 | 0.513 to 0.669 |
| mfsk-s240 | grant-receipt | moto20 | phone | 0 | 9.56 | 150 | 9.56 | 19.12 | 0/150 | 120/150 | 143/150 | 0.729 to 0.856 |
| mfsk-s240 | grant-receipt | moto20 | phone | 10 | 9.56 | 150 | 9.56 | 19.12 | 0/150 | 128/150 | 147/150 | 0.788 to 0.901 |
| mfsk-s240 | grant-receipt | pixel63 | mac | 0 | 9.56 | 150 | 9.56 | 9.56 | 0/150 | 139/150 | 148/150 | 0.873 to 0.959 |
| mfsk-s240 | grant-receipt | pixel63 | mac | 10 | 9.56 | 150 | 9.56 | 9.56 | 0/150 | 138/150 | 148/150 | 0.865 to 0.954 |
| mfsk-s240 | grant-receipt | pixel63 | phone | 0 | 9.56 | 150 | 9.56 | 9.56 | 0/150 | 139/150 | 150/150 | 0.873 to 0.959 |
| mfsk-s240 | grant-receipt | pixel63 | phone | 10 | 9.56 | 150 | 9.56 | 9.56 | 0/150 | 147/150 | 150/150 | 0.943 to 0.993 |
| mfsk-s360 | beacon-reply | moto20 | mac | 0 | 7.40 | 150 | 7.40 | 14.80 | 0/150 | 127/150 | 148/150 | 0.780 to 0.896 |
| mfsk-s360 | beacon-reply | moto20 | mac | 10 | 7.40 | 150 | 7.40 | 14.80 | 0/150 | 134/150 | 148/150 | 0.834 to 0.933 |
| mfsk-s360 | beacon-reply | moto20 | phone | 0 | 7.40 | 150 | 7.40 | 14.80 | 0/150 | 127/150 | 148/150 | 0.780 to 0.896 |
| mfsk-s360 | beacon-reply | moto20 | phone | 10 | 7.40 | 150 | 7.40 | 14.80 | 0/150 | 134/150 | 148/150 | 0.834 to 0.933 |
| mfsk-s360 | beacon-reply | pixel63 | mac | 0 | 7.40 | 150 | 7.40 | 7.40 | 0/150 | 141/150 | 150/150 | 0.890 to 0.968 |
| mfsk-s360 | beacon-reply | pixel63 | mac | 10 | 7.40 | 150 | 7.40 | 7.40 | 0/150 | 148/150 | 150/150 | 0.953 to 0.996 |
| mfsk-s360 | beacon-reply | pixel63 | phone | 0 | 7.40 | 150 | 7.40 | 7.40 | 0/150 | 141/150 | 150/150 | 0.890 to 0.968 |
| mfsk-s360 | beacon-reply | pixel63 | phone | 10 | 7.40 | 150 | 7.40 | 7.40 | 0/150 | 148/150 | 150/150 | 0.953 to 0.996 |
| mfsk-s360 | grant-receipt | moto20 | mac | 0 | 13.52 | 150 | 13.52 | >20 | 0/150 | 0/150 | 94/150 | 0.000 to 0.025 |
| mfsk-s360 | grant-receipt | moto20 | mac | 10 | 13.52 | 150 | 13.52 | >20 | 0/150 | 0/150 | 90/150 | 0.000 to 0.025 |
| mfsk-s360 | grant-receipt | moto20 | phone | 0 | 13.52 | 150 | 13.52 | >20 | 0/150 | 0/150 | 127/150 | 0.000 to 0.025 |
| mfsk-s360 | grant-receipt | moto20 | phone | 10 | 13.52 | 150 | 13.52 | >20 | 0/150 | 0/150 | 133/150 | 0.000 to 0.025 |
| mfsk-s360 | grant-receipt | pixel63 | mac | 0 | 13.52 | 150 | 13.52 | 13.52 | 0/150 | 0/150 | 139/150 | 0.000 to 0.025 |
| mfsk-s360 | grant-receipt | pixel63 | mac | 10 | 13.52 | 150 | 13.52 | 13.52 | 0/150 | 0/150 | 137/150 | 0.000 to 0.025 |
| mfsk-s360 | grant-receipt | pixel63 | phone | 0 | 13.52 | 150 | 13.52 | 13.52 | 0/150 | 0/150 | 141/150 | 0.000 to 0.025 |
| mfsk-s360 | grant-receipt | pixel63 | phone | 10 | 13.52 | 150 | 13.52 | 13.52 | 0/150 | 0/150 | 148/150 | 0.000 to 0.025 |
| hopped-mfsk | beacon-reply | moto20 | mac | 0 | 3.44 | 150 | 3.44 | 3.44 | 144/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| hopped-mfsk | beacon-reply | moto20 | mac | 10 | 3.44 | 150 | 3.44 | 3.44 | 144/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| hopped-mfsk | beacon-reply | moto20 | phone | 0 | 3.44 | 150 | 3.44 | 3.44 | 144/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| hopped-mfsk | beacon-reply | moto20 | phone | 10 | 3.44 | 150 | 3.44 | 3.44 | 144/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| hopped-mfsk | beacon-reply | pixel63 | mac | 0 | 3.44 | 116 | 6.88 | >20 | 40/116 | 60/116 | 102/116 | 0.427 to 0.606 |
| hopped-mfsk | beacon-reply | pixel63 | mac | 10 | 3.44 | 128 | 6.88 | >20 | 52/128 | 80/128 | 115/128 | 0.539 to 0.704 |
| hopped-mfsk | beacon-reply | pixel63 | phone | 0 | 3.44 | 116 | 6.88 | >20 | 40/116 | 61/116 | 102/116 | 0.436 to 0.614 |
| hopped-mfsk | beacon-reply | pixel63 | phone | 10 | 3.44 | 128 | 6.88 | 17.20 | 53/128 | 80/128 | 116/128 | 0.539 to 0.704 |
| hopped-mfsk | grant-receipt | moto20 | mac | 0 | 5.48 | 150 | 5.48 | 5.48 | 0/150 | 139/150 | 150/150 | 0.873 to 0.959 |
| hopped-mfsk | grant-receipt | moto20 | mac | 10 | 5.48 | 150 | 5.48 | 5.48 | 0/150 | 143/150 | 150/150 | 0.907 to 0.977 |
| hopped-mfsk | grant-receipt | moto20 | phone | 0 | 5.48 | 150 | 5.48 | 5.48 | 0/150 | 144/150 | 150/150 | 0.915 to 0.982 |
| hopped-mfsk | grant-receipt | moto20 | phone | 10 | 5.48 | 150 | 5.48 | 5.48 | 0/150 | 144/150 | 150/150 | 0.915 to 0.982 |
| hopped-mfsk | grant-receipt | pixel63 | mac | 0 | 5.48 | 103 | >20 | >20 | 0/103 | 3/103 | 8/103 | 0.010 to 0.082 |
| hopped-mfsk | grant-receipt | pixel63 | mac | 10 | 5.48 | 101 | >20 | >20 | 0/101 | 1/101 | 5/101 | 0.002 to 0.054 |
| hopped-mfsk | grant-receipt | pixel63 | phone | 0 | 5.48 | 138 | 10.96 | >20 | 0/138 | 42/138 | 100/138 | 0.234 to 0.386 |
| hopped-mfsk | grant-receipt | pixel63 | phone | 10 | 5.48 | 145 | 10.96 | >20 | 0/145 | 52/145 | 114/145 | 0.285 to 0.439 |
| frame-bearer | beacon-reply | moto20 | mac | 0 | 9.49 | 150 | 9.49 | 9.49 | 0/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| frame-bearer | beacon-reply | moto20 | mac | 10 | 9.49 | 150 | 9.49 | 9.49 | 0/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| frame-bearer | beacon-reply | moto20 | phone | 0 | 9.49 | 150 | 9.49 | 9.49 | 0/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| frame-bearer | beacon-reply | moto20 | phone | 10 | 9.49 | 150 | 9.49 | 9.49 | 0/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| frame-bearer | beacon-reply | pixel63 | mac | 0 | 9.49 | 150 | >20 | >20 | 0/150 | 0/150 | 0/150 | 0.000 to 0.025 |
| frame-bearer | beacon-reply | pixel63 | mac | 10 | 9.49 | 150 | >20 | >20 | 0/150 | 0/150 | 0/150 | 0.000 to 0.025 |
| frame-bearer | beacon-reply | pixel63 | phone | 0 | 9.49 | 150 | >20 | >20 | 0/150 | 0/150 | 0/150 | 0.000 to 0.025 |
| frame-bearer | beacon-reply | pixel63 | phone | 10 | 9.49 | 150 | >20 | >20 | 0/150 | 0/150 | 0/150 | 0.000 to 0.025 |
| frame-bearer | grant-receipt | moto20 | mac | 0 | 9.49 | 150 | 9.49 | 9.49 | 0/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| frame-bearer | grant-receipt | moto20 | mac | 10 | 9.49 | 150 | 9.49 | 9.49 | 0/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| frame-bearer | grant-receipt | moto20 | phone | 0 | 9.49 | 150 | 9.49 | 9.49 | 0/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| frame-bearer | grant-receipt | moto20 | phone | 10 | 9.49 | 150 | 9.49 | 9.49 | 0/150 | 150/150 | 150/150 | 0.975 to 1.000 |
| frame-bearer | grant-receipt | pixel63 | mac | 0 | 9.49 | 150 | >20 | >20 | 0/150 | 0/150 | 0/150 | 0.000 to 0.025 |
| frame-bearer | grant-receipt | pixel63 | mac | 10 | 9.49 | 150 | >20 | >20 | 0/150 | 0/150 | 0/150 | 0.000 to 0.025 |
| frame-bearer | grant-receipt | pixel63 | phone | 0 | 9.49 | 150 | >20 | >20 | 0/150 | 0/150 | 0/150 | 0.000 to 0.025 |
| frame-bearer | grant-receipt | pixel63 | phone | 10 | 9.49 | 150 | >20 | >20 | 0/150 | 0/150 | 0/150 | 0.000 to 0.025 |

## False acquisition on negative audio

| Corpus | Candidate | Direction | Audio h | Detections | Deliveries |
|---|---|---|---:|---:|---:|
| retained-bulk-ofdm | compact-ofdm | - | 1.78 | 326 | 0 |
| retained-bulk-ofdm | frame-bearer | m2p | 1.78 | - | 0 |
| retained-bulk-ofdm | frame-bearer | p2m | 1.78 | - | 0 |
| retained-bulk-ofdm | hopped-mfsk | - | 1.78 | 6 | 0 |
| retained-bulk-ofdm | mfsk-s240 | - | 1.78 | 6 | 0 |
| retained-bulk-ofdm | mfsk-s360 | - | 1.78 | 6 | 0 |
| retained-room-tone | compact-ofdm | - | 1.00 | 0 | 0 |
| retained-room-tone | frame-bearer | m2p | 1.00 | - | 0 |
| retained-room-tone | frame-bearer | p2m | 1.00 | - | 0 |
| retained-room-tone | hopped-mfsk | - | 1.00 | 0 | 0 |
| retained-room-tone | mfsk-s240 | - | 1.00 | 0 | 0 |
| retained-room-tone | mfsk-s360 | - | 1.00 | 0 | 0 |
| synthesized-pink | compact-ofdm | - | 1.00 | 0 | 0 |
| synthesized-pink | frame-bearer | m2p | 1.00 | - | 0 |
| synthesized-pink | frame-bearer | p2m | 1.00 | - | 0 |
| synthesized-pink | hopped-mfsk | - | 1.00 | 0 | 0 |
| synthesized-pink | mfsk-s240 | - | 1.00 | 0 | 0 |
| synthesized-pink | mfsk-s360 | - | 1.00 | 0 | 0 |
| synthesized-white | compact-ofdm | - | 1.00 | 0 | 0 |
| synthesized-white | frame-bearer | m2p | 1.00 | - | 0 |
| synthesized-white | frame-bearer | p2m | 1.00 | - | 0 |
| synthesized-white | hopped-mfsk | - | 1.00 | 0 | 0 |
| synthesized-white | mfsk-s240 | - | 1.00 | 0 | 0 |
| synthesized-white | mfsk-s360 | - | 1.00 | 0 | 0 |
