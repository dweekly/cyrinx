# Changelog entries waiting to be collected

A pull request adds its changelog entry here as a new file, instead of editing
[CHANGELOG.md](../CHANGELOG.md). When several pull requests edit the same
section of that file, each merge puts the others in conflict, and resolving the
conflict runs all of their checks again.

- Name the file after the change, for example `shared-reply-timer.md`.
- Write the entry as it should read in the changelog: a bullet that starts with
  a bold sentence, says what was measured or only simulated, and names the PR.
- Start links with `/`, as in `/docs/LIVE_LINK.md`, so that they work both here
  and in the changelog.
- To correct an entry that is still here, edit its file. To correct one that is
  already in `CHANGELOG.md`, edit it there.

Whoever prepares a release moves the entries into `CHANGELOG.md`, in a sensible
order, and deletes their files in the same pull request.
