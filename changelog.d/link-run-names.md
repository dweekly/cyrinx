- **The Android test app's `link` and `link_selftest` commands refuse an
  `out_name` that an earlier run used.** The events file was overwritten, but the
  earlier run's received messages and summary stayed and could be taken for the
  new run's.
