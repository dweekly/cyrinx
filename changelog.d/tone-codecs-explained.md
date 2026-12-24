- **Two of the older tone codecs read back their own messages again** (PR #NNN), on the
  Mac and on Android. The basic codec's decoder read every byte one place late, so only
  an empty message passed. The keypad-tone codec chose its timing badly and missed 14
  of 40 clean recordings and got one wrong; it now reads all 40. The Mac's basic codec
  also dropped a message whose end had not arrived yet. All six tone codecs now have a
  test in each language and, in Swift, a comment on what they send and what they cannot
  do. The live link does not use them.
