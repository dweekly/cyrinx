- **Making or reading a sound no longer crashes when memory runs out.** The bulk codec used its first
  buffers without checking that it had got them: about 20 while encoding a frame and 28 while decoding
  one. Both calls now report the failure. Tested by refusing each request in turn; the sounds and the
  decoded results are unchanged for all 18 profiles.
