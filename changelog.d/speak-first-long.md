- **A quiet connection's second device sends a longer message at once too,** up to what
  fits in one turn (about 10 kilobytes), where it used to ask for its turn first. In
  simulation a message of 700 bytes was confirmed after 3.4 seconds, not 6.0, and one of
  5,000 bytes after 10.6, not 13.2 ([docs](/docs/SESSION_ENGINE.md)).
- **When nothing is heard back, a message of a few sentences is repeated at once,** not
  only announced again. In simulation with one sound in ten lost, 700 bytes were confirmed
  after 9.6 seconds on average, not 12.2 ([docs](/docs/SESSION_MESSAGES.md)).
- **Either device can end a quiet connection at once.** The one that did not open it
  waited up to 20 seconds for a turn before it said so, and could give up before that.
