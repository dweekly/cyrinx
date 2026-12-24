- **Two of the older tone codecs read back their own messages again** (PR #314), on the
  Mac and on Android. The basic codec's decoder read every byte one place late, so it
  lost every message that was not empty. The keypad-tone codec chose its timing badly
  and missed 14 of 40 clean recordings and got one wrong; it now reads all 40. The basic
  codec also no longer takes another codec's sound for its own, and waits for a message
  that has only partly arrived. All six tone codecs now have a test in each language
  and, in Swift, a comment on what they send and what they cannot do. The live link does
  not use them.
