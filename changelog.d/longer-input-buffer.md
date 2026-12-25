- **The live link keeps three seconds of captured audio while its worker is busy, not
  two.** On a slow phone one hard frame can take that long to decode, and sound that
  arrived meanwhile was lost ([docs](/docs/LIVE_LINK.md#limits)).
