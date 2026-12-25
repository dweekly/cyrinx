- **A release can be tried without publishing it** (PR #379, `release-rehearsal`, [steps](/docs/RELEASING.md)). It sets
  the version on a throwaway copy, collects the changelog and uses the library from outside projects: on a Mac,
  for iPhone, on Linux, and in an Android app made from the app guide.
- **A program written in C can use the Swift package on Linux.** It did not link, because the package did not
  ask for the maths library.
- **The Android messaging library's own tests also run inside another project.**
- **The iPhone audio code compiles with Xcode 16.4 again.** It used a name that only Xcode 26 knows.
