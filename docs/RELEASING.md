# Making a release

## In plain English

A release is a tag on one commit, a page on GitHub with notes, and version numbers that agree. Nobody
uploads a package: a Swift project asks GitHub for the tag, and an Android project builds the source.
A tag can't be taken back once others use it, so the steps before it can be tried without publishing anything.

## The steps, in order

Write the version without a `v` in commands, for example `3.0.0`. A preview can be `3.0.0-beta.1`: a Swift
project gets that only if it asks for it by name, so it can't reach anyone by accident. People who wrote
`from: "2.0.0"` stay on 2.x either way.

1. **Rehearse.** On GitHub, open Actions, then release-rehearsal, and choose Run workflow. It sets the version
   on a throwaway copy and uses it from outside: a Mac, an iPhone build, Linux, and an Android app made from
   [the app guide](ADD_TO_YOUR_APP.md). Its summary lists what step 2 leaves to a person.
2. **Prepare, in one pull request.**
   - `python3 scripts/release/prepare.py collect 3.0.0` sets the version in the C core, its test, the README
     and the website, and moves the files of `changelog.d` into `CHANGELOG.md`, in the order they were merged.
   - Read the new changelog section. Put the most important entries first.
   - Write `docs/releases/v3.0.0.md`, the notes.
   - `python3 scripts/release/prepare.py check 3.0.0` lists what is left, such as text that calls a library
     "not in a release". Repeat it until it says "Ready".
3. **Measure the release build** with real devices, if the notes claim numbers for it. Changes to the signal
   after that make the numbers those of another build.
4. **Merge** when every check is green, and wait for the checks of `main` on the merged commit. Some run only
   there: the whole test suite on a Mac, and the thread checks over all tests.
5. **Tag that commit.** Publishing starts here, and it is the maintainer's decision.

   ```sh
   git fetch origin
   git tag -a v3.0.0 -F docs/releases/v3.0.0.md THE_COMMIT
   git push origin v3.0.0
   ```

6. **Make the GitHub release** from the tag, with the notes. For a preview, tick "Set as a pre-release".
   ```sh
   gh release create v3.0.0 --verify-tag --prerelease --notes-file docs/releases/v3.0.0.md \
       --title "v3.0.0: TITLE"
   ```

   Earlier releases attached the papers. The Android chat app can be attached too: the `linux-gates` run of the
   commit keeps it for 14 days as `cyrinx-chat-android-preview`. It is signed with a throwaway key, so a later
   build can't update it in place ([LIVE.md](../Apps/Chat/LIVE.md)).
7. **Check from outside:** a new Swift project with `.package(url: "https://github.com/dweekly/cyrinx.git",
   exact: "3.0.0")` builds.
8. **Publish the website**, which merging does not do ([site/README.md](../site/README.md)).

## What has its own version

The sample and test apps count their own versions, and the signal formats and the diagnostic files have
numbers that a release does not change
([ADR 0001](adr/0001-canonical-ownership-and-versioning.md#version-axes)).
