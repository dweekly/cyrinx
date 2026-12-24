- **A chat message goes out only on the connection it was written for.** One that was still waiting when
  its connection ended could have gone to the next device that connected. It now fails, and the app shows
  that. If the app falls so far behind that it misses what happened to the connection, it ends the session
  and says so. Simulation only (PR 318).
