- **Stopping a live link no longer loses messages that had already arrived.** A
  message that waited for room in the link's store was dropped at `stop`, even
  when its sender had been told that it was delivered. It can now be claimed
  after the stop. Simulation only ([PR 315](https://github.com/dweekly/cyrinx/pull/315)).
