- **The Android test app can hold a conversation on one connection.** Its `link`
  command takes `exchange`, `exchange_first` and `think_ms`: after the opening
  messages the two phones take turns sending short texts, with a set pause before
  each, so the time from sending to receipt can be measured on a connection that
  is already open ([LIVE_LINK.md](/docs/LIVE_LINK.md)). An earlier version of
  the command ran on two phones; this one is unit-tested and built only (#305).
