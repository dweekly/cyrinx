- **A receipt is no longer left out because its sender decided too early.** With
  `CYRINX_SESSION_SPEAK_UP` the session engine puts nothing together while a sound is
  still coming in. Before, a text or an offered turn that fell due in that time went out
  right after the peer's text without its receipt, which came about 3 seconds later
  ([docs](/docs/SESSION_ENGINE.md#connections-and-turns)).
