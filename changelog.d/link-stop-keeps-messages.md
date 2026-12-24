- **Stopping a live link loses fewer messages that had already arrived.** A
  message that waited for room in the link's mailbox was always dropped at
  `stop`, even when its sender had been told that it was delivered. Now it moves
  into the mailbox if there is room by then, and can be claimed after the stop.
  So claim what is there before you stop. Simulation only
  ([PR 315](https://github.com/dweekly/cyrinx/pull/315)).
