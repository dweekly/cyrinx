# The original transport API

## In plain English

This describes the first Cyrinx protocol, reached through `CyrinxSession` in Swift and `cyrinx.h` in
C. It aimed for near-inaudible sound between 18.5 and 23.5 kHz. It works, but carried under 0.3 kbps
over the air as measured, and it is **not** the fast audible codec (`BulkPHY`, `BatchPHY`) or the
newer link between devices ([LIVE_LINK.md](LIVE_LINK.md)). It remains because it is part of the
released 2.x interface and the loopback examples use it. New work should not start here.

"Gear" below means a speed setting: the protocol changes gear as conditions change. Other terms are in
the [glossary](GLOSSARY.md).

## Implemented Protocol Model

- `G1 Discovery`: finds the other device, using a Zadoff-Chu (ZC) preamble, a known sequence
  that also measures timing and carrier frequency offset (CFO, the pitch error between devices)
- `G2 Robust`: D-CSS fallback mode
- `G3 Turbo`: legacy transport OFDM mode (`QPSK`, `16QAM`, `64QAM experimental`)
- Legacy transport-PHY constants (the newer codec uses a 2,048-point Fourier transform, or FFT, in
  its touching-distance profiles and 8,192 points in its desk profiles):
  - FFT size: `1024`
  - Subcarrier spacing: `46.875 Hz`
  - Active carriers: `106`
  - Default CP: `96 samples` (~2 ms @ 48 kHz)

## Stream Model

- `stream_id = 0` is reserved for control frames.
- Applications send on stream IDs `1...4095`.
- Each received payload includes stream metadata:
  - `stream_id`
  - `priority` (`0...3`)
  - `flags` (`FIN`, `RST`)

## Error Codes

`cyrinx` status codes are stable across the C and Swift APIs.

- Swift:
  - `CyrinxError` now includes `statusCode`, `statusName`, and `statusDescription`.
  - `Cyrinx.explainStatus(code)` returns a log-friendly single-line summary.
- C:
  - `cyrinx_status_name(int status)` returns symbolic names like `CYRINX_ERR_TIMEOUT`.
  - `cyrinx_status_description(int status)` returns a human-readable explanation.

Common status values:

- `0` (`CYRINX_OK`): success.
- `-1` (`CYRINX_ERR_INVALID_ARGUMENT`): invalid input parameter.
- `-2` (`CYRINX_ERR_NOT_RUNNING`): session not started.
- `-3` (`CYRINX_ERR_BUFFER_TOO_SMALL`): caller buffer too small.
- `-4` (`CYRINX_ERR_TIMEOUT`): timed out waiting for link progress/ACK.
- `-5` (`CYRINX_ERR_CRC`): frame integrity check failed.
- `-6` (`CYRINX_ERR_BUSY`): operation blocked by current activity.
- `-7` (`CYRINX_ERR_UNSUPPORTED`): feature not available in this build/backend.
- `-8` (`CYRINX_ERR_STATE`): wrong state for this API call.
- `-9` (`CYRINX_ERR_INTERNAL`): internal failure.

For HIL diagnostics, `CyrinxSession.playLocalAudibleBeacon()` emits a role-distinct audible pattern so you can verify local speaker output independent of link decode success.

## Apple-Targeted Configuration Hooks

`cyrinx_config_t` includes policy/config controls to support the Apple-specific deployment profile:

- `sample_rate_hz` (`48k` default)
- `tx_gain_cap` (`0.70` default)
- `spectral_leakage_limit_dbfs`
- `ofdm_cp_samples_default` / `ofdm_cp_samples_min`
- `enable_sensor_assisted_arc`
- `enable_dynamic_cp`
- `enable_sfbc_static_mode`
