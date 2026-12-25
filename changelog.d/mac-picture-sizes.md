- **The Mac chat app sends pictures of nearly twice the size in the same time** (PR 334)**.** A "small" picture from a Mac now fills
  one of its sound frames, 10,321 bytes instead of 5,361, and "large" goes in one part instead of two. In
  simulation, from connecting to the receipt, small still takes 9 seconds, medium holds 20,737 bytes in 13, and
  large 31,153 in 17, where 32,451 took 29. Phones send as before.
- **The chat app no longer forgets to confirm a picture when the connection breaks just after it arrived** (PR 334)**.**
  It keeps that answer for the device it is owed to and sends it when the two connect again. Both apps must keep
  running, and it gives up after ten tries. Until now the sender waited a minute and then sent the last part again.
