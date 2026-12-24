- **Sends tied to a connection** (PR #296, `cyrinx_link_send_on`): the link refuses a
  message whose connection has ended, instead of moving it to the connection
  that took its place. `cyrinx_link_mailbox_peek_entry` says on which connection
  a received message arrived, and what its device called itself. Neither proves
  who is there. Both are available on Android too.
  Simulation only.
