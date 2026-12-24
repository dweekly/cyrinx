- **A data block that belongs to no known message no longer keeps a dead
  connection open.** Any block naming an older message used to count as hearing
  the peer and postponed the connection's timeout, even if that message was
  never announced or the block could not be part of it. Tested in the simulated
  session tests only.
