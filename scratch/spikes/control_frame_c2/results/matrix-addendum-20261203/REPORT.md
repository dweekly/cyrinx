# Comparison 2 addendum: compact OFDM through the device-pair matrix

Simulated through responses swept on 2026-12-02 (`m1-20261202-210531`), after the design was frozen; not retuned. Not an over-the-air result.

| Link | Gain dB | Response cut (ms) | Room tone dBFS | 16 B, 0 dB | 16 B, 10 dB | 64 B, 0 dB | 64 B, 10 dB | Wrong |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| mac>pixel | -37.7 | 361 | -81.5 | 300/300 | 300/300 | 300/300 | 300/300 | 0 |
| mac>moto | -20.2 | 362 | -69.0 | 300/300 | 300/300 | 300/300 | 300/300 | 0 |
| pixel>mac | -23.3 | 363 | -43.7 | 300/300 | 300/300 | 300/300 | 298/300 | 0 |
| pixel>moto | -26.4 | 347 | -73.4 | 300/300 | 300/300 | 300/300 | 300/300 | 0 |
| moto>mac | -8.7 | 363 | -39.3 | 300/300 | 300/300 | 300/300 | 300/300 | 0 |
| moto>pixel | -33.5 | 348 | -83.4 | 300/300 | 300/300 | 300/300 | 300/300 | 0 |

## Transactions within 10 s (observed sequences, as `spike.py`)

| Pair | Initiator | Transaction | Att dB | Sequences | Within 5 s | Within 10 s | Wilson 95% |
|---|---|---|---:|---:|---:|---:|---|
| mac-pixel | mac | beacon-reply | 0 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| mac-pixel | mac | beacon-reply | 10 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| mac-pixel | mac | grant-receipt | 0 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| mac-pixel | mac | grant-receipt | 10 | 150 | 148/150 | 150/150 | 0.975 to 1.000 |
| mac-pixel | pixel | beacon-reply | 0 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| mac-pixel | pixel | beacon-reply | 10 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| mac-pixel | pixel | grant-receipt | 0 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| mac-pixel | pixel | grant-receipt | 10 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| mac-moto | mac | beacon-reply | 0 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| mac-moto | mac | beacon-reply | 10 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| mac-moto | mac | grant-receipt | 0 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| mac-moto | mac | grant-receipt | 10 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| mac-moto | moto | beacon-reply | 0 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| mac-moto | moto | beacon-reply | 10 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| mac-moto | moto | grant-receipt | 0 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| mac-moto | moto | grant-receipt | 10 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| pixel-moto | pixel | beacon-reply | 0 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| pixel-moto | pixel | beacon-reply | 10 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| pixel-moto | pixel | grant-receipt | 0 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| pixel-moto | pixel | grant-receipt | 10 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| pixel-moto | moto | beacon-reply | 0 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| pixel-moto | moto | beacon-reply | 10 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| pixel-moto | moto | grant-receipt | 0 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
| pixel-moto | moto | grant-receipt | 10 | 150 | 150/150 | 150/150 | 0.975 to 1.000 |
