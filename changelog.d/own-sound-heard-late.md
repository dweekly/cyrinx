- **A device no longer mistakes its own sound, heard late, for another
  station** (#236). Phones play sound a moment after the app hands it over,
  0.2 to 0.3 seconds on the two bench phones. The live link then could take its
  own frame for somebody else's and wait for it to end before sending again. It
  now measures that delay from its own beacons. Only simulated: with playback
  250 to 490 milliseconds late, a device sends as promptly as with none after
  its first beacon, and still waits for another device that starts at about the
  same time.
