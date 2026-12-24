- **A phone whose app dies in the middle of a conversation is connected to
  again sooner.** The other phone waited for the old connection to time out,
  because a restarted app comes back under a new identity. It now gives up once
  the old one has been silent for longer than a turn takes and a new device that
  accepts connections has appeared. Only simulated: 12 restarts took 55 to 126
  seconds from the restart to the new connection, 88 seconds on average, instead
  of 149 to 173, 158 on average.
