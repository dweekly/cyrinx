# Making a release

## In plain English

A release is a tag on one commit, a page on GitHub with notes, and version numbers that agree. Nobody
uploads a package: a Swift project asks GitHub for the tag, and an Android project builds the source.
A tag can't be taken back once others have used it, because Swift remembers what it pointed to. So never move
or reuse one: publish the next number instead. Everything before the tag can be tried without publishing.

## Decide first

These are the maintainer's decisions:

- **Is it ready?** For 3.0 the [plan](CYRINX_3_PLAN.md) asks for short messages both ways between idle devices,
  in two rooms, with an iPhone among them and every attempt counted. Meet that, or write down that the claim is
  smaller.
- **Which number?** Swift looks only at the tag, not at GitHub's "pre-release" box. `3.0.0` is a stable release
  to it. `3.0.0-beta.1` reaches only projects that name a beta themselves, which suits a preview. Projects
  that wrote `from: "2.0.0"` stay on 2.x either way.

## The steps, in order

The commands say `3.0.0`; write your number, without a `v` where there is none here.

1. **Rehearse.** On GitHub, open Actions, then release-rehearsal, and choose Run workflow. It sets the version
   on a throwaway copy and uses it from outside: on a Mac, for iPhone, on Linux, and in an Android app made from
   [the app guide](ADD_TO_YOUR_APP.md). Its summary lists what step 2 leaves to a person.
2. **Prepare, in one pull request.** Leave it open until everything else is ready.
   - `python3 scripts/release/prepare.py collect 3.0.0` sets the version in the C core, its test, the README,
     the app guide and the website, and moves the files of `changelog.d` into `CHANGELOG.md`. Run it again when more arrive.
   - `CYRINX_DIAG_WRITE_FIXTURES=1 swift test --filter exportMatchesTheCommittedFixture` writes the stored
     diagnostic file anew: it names the version, and a test compares it. On Linux, first run
     `swift build --product cyrinxPackageTests` and add `--skip-build`.
   - Read the new changelog section. Put the most important entries first.
   - Write `docs/releases/v3.0.0.md`: what is new, what was measured and how, and the known limits.
   - `python3 scripts/release/prepare.py check 3.0.0` lists what is left, such as text that calls a library
     "not in a release". Repeat it until it says "Ready". It knows common phrases only, so read the
     pages as well.
3. **Run what no automatic check runs:** the [local list](../CONTRIBUTING.md#continuous-integration), and the measurements
   with real devices that the notes claim. A later change to the signal makes them those of another build.
4. **Merge,** and wait for the checks of `main` on the merged commit. Some run only there: the whole test suite
   on a Mac, and the thread checks over all tests. From now on the README names a version that does not
   exist yet, so do the next step the same day.
5. **Tag that commit. This publishes.** In a clean checkout, one line at a time, and stop if one fails:

   ```sh
   git fetch origin --tags
   git tag --list v3.0.0                                        # must print nothing
   git checkout THE_COMMIT && python3 scripts/release/prepare.py check 3.0.0
   git tag -a v3.0.0 -m "Cyrinx 3.0.0"
   git push origin v3.0.0
   git ls-remote origin 'v3.0.0^{}'                             # must print THE_COMMIT
   ```

6. **Try it from outside,** before telling anyone: a new Swift project with
   `.package(url: "https://github.com/dweekly/cyrinx.git", exact: "3.0.0")` builds, and so does the
   guide's Android app with the repository at the tag.
7. **Make the GitHub release.** `--prerelease` is for a test version and leaves the previous one
   marked as the latest; the README must then say so. Leave it out for a full release.

   ```sh
   gh release create v3.0.0 --verify-tag --prerelease --notes-file docs/releases/v3.0.0.md \
       --title "v3.0.0: TITLE"
   ```

   Earlier releases attached the papers. The Android chat app can be attached too: the `linux-gates` run of the
   commit keeps it for 14 days as `cyrinx-chat-android-preview`. It is signed with a throwaway key, so a later
   build can't update it in place ([LIVE.md](../Apps/Chat/LIVE.md)).
8. **Publish the website,** which merging does not do ([site/README.md](../site/README.md)).

## What has its own version

The sample and test apps count their own versions, and the signal formats and the diagnostic files have
numbers that a release does not change
([ADR 0001](adr/0001-canonical-ownership-and-versioning.md#version-axes)).
