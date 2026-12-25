- **Pull requests use fewer Mac minutes** (PR #354): the tone codec tests run few recordings under the
  sanitizers, and the research suites that need no Mac run on Linux, and on a Mac only after a merge.
- **The basic tone codec of the 2.x test tools decodes about 70 times faster** (PR #354), with the same
  results on 48 random recordings: it measured the same stretch of sound again and again. The live link does
  not use it.
