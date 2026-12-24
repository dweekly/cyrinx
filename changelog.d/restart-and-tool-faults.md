- **A device that restarts while another is calling it is connected to again
  sooner** (PR #288). A restarted device comes back under a new identity, and
  the caller went on asking for the old one. Simulated: 69 to 91 seconds until
  the two were connected; before, five of six pairs were still apart after
  five minutes.
- **Faults in tools, reports and tests** (PR #288).
  - Release builds of the Android test app refuse the older bench commands, and
    debug builds keep their files inside the app's own directory.
  - Diagnostic bundles accept session steps that carry a message or a bulk
    frame. The limit was 64 bytes and is now 65,536. Older libraries refuse to
    decode such a step.
  - Channel reports hold out-of-range values at the limit instead of wrapping.
  - `cyrinx_send_stream` with the largest retry limit gives up after 256
    attempts instead of trying for ever.
  - The ranging functions no longer report an arrival inside a stretch the
    caller blanked.
