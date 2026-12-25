- **A decoder that runs out of memory at its last step says so.** It reported a
  clean frame as wholly damaged, or crashed; the streaming receiver now tries
  the frame again. Tested by failing each of those allocations.
