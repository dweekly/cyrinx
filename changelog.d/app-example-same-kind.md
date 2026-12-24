- **The app example can talk to a device of its own kind** (PR #303):
  `SoundLink.swift` listens for the format its own device sends as well as the
  other one, so two Macs or two phones can connect. All four pairings of Mac and
  phone passed in simulation; two Macs are untested over the air
  ([guide](/docs/ADD_TO_YOUR_APP.md)).
