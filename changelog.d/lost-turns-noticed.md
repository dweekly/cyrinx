- **A lost turn is noticed sooner when a third device is near, or when the other device speaks up.** The device
  that opened a connection waits for an answer after it hands over the turn. If that turn was lost, every sound
  of a third device made it wait longer, and so did a text the other side had sent without a turn. Only simulated:
  in 24 conversations beside a third device the slowest text took 18 seconds instead of 31, and the mean went from
  4.0 to 3.8. Short texts sent without a turn now say so (flags, bit 1); older development builds ignore those.
