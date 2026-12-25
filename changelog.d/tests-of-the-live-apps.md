- **More of the messaging code is tested automatically** (PR #371). On Android,
  the unit tests now run the message library and the chat's live link with the
  real C code, two at a time and without sound; before, that needed a phone. The
  Mac chat's live connection is tested on Linux. A test refuses the live link
  memory, request by request: no message was lost or damaged.
