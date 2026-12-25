# Contributing to Cyrinx

Thanks for your interest. Cyrinx is a research prototype that sends data
between nearby devices with sound; see
[README.md](README.md) for scope and measured results, and
[ROADMAP.md](ROADMAP.md) for the active post-2.0 engineering priorities.

## Ground rules

- **Measured, not assumed.** This project values *measured* over-the-air
  goodput over simulation or capacity calculations. If you claim a result,
  include how it was measured (hardware, geometry, byte-verified goodput).
  See [docs/NEGATIVE_FINDINGS.md](docs/NEGATIVE_FINDINGS.md) for hard-won dead
  ends — please don't make us rediscover them.
- **Ship the spike.** Standalone validators (e.g. `scratch/fft/`) stay in the
  repo as reproducible diagnostics rather than being deleted after they pay off.
- **Cross-implementation parity.** The portable C in `Sources/CCyrinx` is the
  modem that apps use; Swift and Kotlin call it. The Python modem is the
  reference that the golden vectors come from. Older Swift and Kotlin versions
  remain for research and for the test apps. Check a change to one against the [golden vectors](Tests/Fixtures/golden/README.md)
  (saved input with a known right answer) so that the others stay in agreement.

## Development

```bash
swift test            # Swift + C unit tests (on Linux: ./scripts/test-package.sh)
./scripts/check.sh    # format-check + lint + tests (the full gate)
```

- Format before committing: `./scripts/format.sh`.
- Keep `swift test` green. New behavior gets a test; new measured results get a
  note in the relevant `docs/` file with a "fresh as of" date.
- Don't hardcode undocumented constants — cite the source (datasheet, SDK
  header, or measurement) in a comment.
- **swift-format is pinned to `604.0.0`** (see `scripts/swift-format-version.sh`,
  which `format.sh`/`format-check.sh` source and enforce). Install it with
  `brew install swift-format`. If your local version drifts, the gate fails
  loudly instead of silently reformatting to different rules — that drift is
  exactly what caused issue #25 (~900 stale violations on `main`). Note that
  Homebrew's `swift-format` and the Xcode-toolchain one (`xcrun --find
  swift-format`) are different binaries and can disagree; make sure the one
  on `PATH` is the pinned one (`which swift-format`).

### Resolving API inventory conflicts

Branches that add public symbols all edit `docs/api-inventory.json` and the
counts in `docs/API_INVENTORY.md`, so merging `main` into one usually
conflicts in both. Resolve any other conflicts (sources first), then:

```bash
./scripts/resolve-api-inventory.sh   # merges both sides, regenerates, checks, stages
git commit
```

It unions the two inventories by stable ID, keeps reviewed entries and
reviewed removals from either side, re-extracts technical fields from the
working tree, merges the document's prose, re-renders its counts, runs
`./scripts/check-api-inventory.sh`, and stages both files only if that passes.
It stops and names the IDs when both sides reviewed the same entry differently;
settle those by hand. It refuses to overwrite staged or unstaged edits you made
to either file (commit them first, or pass `--force-overwrite`), and outside a
merge in progress it needs explicit `--ours REF --theirs REF`.

Optionally, let `git merge` do this itself (local to your clone):

```bash
./scripts/install-inventory-merge-driver.sh
# same as: git config merge.api-inventory.driver './scripts/resolve-api-inventory.sh --merge-driver %O %A %B %P'
```

The driver merges the data during the merge but cannot re-extract the sources
or run the check, so run `./scripts/check-api-inventory.sh` after the merge; if
it reports changed declarations, `./scripts/check-api-inventory.sh --write`
refreshes them for review. Without the setting, git merges the two files as
plain text.

## Continuous integration

`.github/workflows/linux-gates.yml` runs the Linux gates on GitHub-hosted `ubuntu-24.04`
runners, on every pull request (forks included) and every push to `main`, and on demand. A change
that touches only Markdown files, `docs/` or `site/` skips it; the `static` job, in
`.github/workflows/static-gates.yml`, always runs. The jobs use no secrets and get a read-only token.

The jobs run on hosted runners rather than on a maintainer's own machine because this repository
is public: a runner registered to it serves any workflow that asks for its labels, including one
a fork's pull request adds, and a personal-account repository cannot restrict that. The owner
chose hosted runners on 2026-12-01. Moving the jobs back to a self-hosted machine would need a
separate private dispatcher repository that runs only commits already on this repository's
branches.

Every tool version is pinned in `scripts/ci/toolchain.sh`, which checks each downloaded archive
against a SHA-256 before unpacking it. Each job unpacks its tools into a fresh directory; the
Swift archives are kept between runs with `actions/cache` only to save time, and a cached
archive is checked against its pin on every run like a fresh download. Android SDK packages are
installed by `sdkmanager` on every run and their revisions checked.

Each CI step and its local equivalent, from the repository root:

| CI job | Step | Local command |
| --- | --- | --- |
| static | Claims gate | `./scripts/check-claims.sh --self-test && ./scripts/check-claims.sh` |
| static | Format and KISS FFT integrity | `PATH="$PWD/.venv/bin:$PATH" ./scripts/format-check.sh` (clang-format from `scripts/ci/requirements.txt`) |
| static | SwiftLint baseline, ShellCheck | `./scripts/lint.sh` |
| static | API inventory checker | `./scripts/check-api-inventory.sh --test && ./scripts/check-api-inventory.sh --structural-only` |
| static | Skipped-test detector | `.venv/bin/python scripts/ci/check-test-results.py --self-test` |
| static | No writable global or `static` variable in the C core | `./scripts/check-shared-state.sh` (Linux) |
| c-core | Batch replay: C (KISS FFT, and again under ASan/UBSan), Swift `BatchPHY`, Kotlin/JNI | `.venv/bin/python scripts/check-batch-replay.py --digital-only` |
| c-core | Replay negative controls | `.venv/bin/python Tests/BatchReplay/check-mask-order.py`, `check-manifest-validation.py`, `check-negative-controls.py` (same directory) |
| c-core | A refused memory request is reported or does no harm: codec and live link (ASan/UBSan) | `.venv/bin/python Tests/BatchReplay/check-memory-failures.py` |
| c-core | C layout on four Android ABIs (NDK 27.2) | `.venv/bin/python scripts/check-abi-layout.py` |
| android | Chat envelope oracle | `.venv/bin/python Apps/Chat/fixtures/tools/generate_golden.py --self-test` |
| android | Chat Gradle | `cd Apps/Chat/android && ./gradlew --no-daemon check :app:testDebugUnitTest :app:assembleDebug` |
| android | HIL Gradle | `cd Apps/HIL/android && ./gradlew --no-daemon testDebugUnitTest assembleDebug` |
| android | Kotlin against the real C code: the message library and the chat's live link, two at a time | part of the two lines above. They build the JNI library for your computer first, with its C compiler |
| android | No skipped tests, every module with `src/test` ran some | `.venv/bin/python scripts/ci/check-test-results.py junit <module>/build/test-results...` |
| chatkit-swift | CyrinxChatKit on Linux | `swift test --package-path Apps/Chat/CyrinxChatKit -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors` |
| chatkit-swift | CyrinxChatApp and CyrinxChatLive on Linux, with a stand-in for Apple's CryptoKit and no pictures decoded | `swift test --package-path Apps/Chat/apple/CyrinxChatApp`, and the same with `CyrinxChatLive` |
| chatkit-swift | No skipped tests | add `--xunit-output artifacts/ci-logs/chatkit-xunit/TEST-chatkit.xml` to the first of them (create the directory first; use another for each package), then `.venv/bin/python scripts/ci/check-test-results.py junit artifacts/ci-logs/chatkit-xunit` |
| core-tests | The tests of the C core with every seed, on arm64 | `./scripts/test-package.sh` (needs the locales below; arm64 needs only `toolchain.sh shell swift`) |
| core-sanitizers | The tests of the C core under the address sanitizer, with leak checks (arm64 on pull requests, x86_64 on `main`) | `./scripts/test-sanitizers.sh address` (needs the `de_DE`, `ps_AF` and `fr_FR` UTF-8 locales) |
| core-sanitizers | On pull requests: those that use threads, under the thread sanitizer | `./scripts/test-sanitizers.sh thread --threaded-only` |
| core-sanitizers | On `main` only: all of them under the thread sanitizer | `./scripts/test-sanitizers.sh thread` |

On Linux x86_64, to reproduce CI exactly:

```sh
exports="$(scripts/ci/toolchain.sh shell swift static jdk kotlin android)" && eval "$exports"
python3 -m venv .venv                                  # if this checkout has none
.venv/bin/pip install -r scripts/ci/requirements.txt   # the pinned clang-format
export PATH="$PWD/.venv/bin:$PATH"                     # so format-check.sh uses it
export GRADLE_USER_HOME="$HOME/.cache/cyrinx-ci/gradle"   # Gradle sees only the pinned JDKs
mkdir -p "$GRADLE_USER_HOME" && printf '%s\n' org.gradle.java.installations.auto-download=false \
    org.gradle.java.installations.auto-detect=false \
    "org.gradle.java.installations.paths=$CYRINX_GRADLE_JDKS" >"$GRADLE_USER_HOME/gradle.properties"
```

The tools go under `~/.cache/cyrinx-ci`. On macOS use the tools named above.

Five other workflows also use GitHub-hosted runners: `batch-replay.yml` replays the fixtures on
macOS with both FFT backends when the C core or the replay changes, `chat-c3-28.yml` runs a
Swift 6.0 compatibility lane and the macOS chat suites when the chat apps change, `research.yml` runs the
research suites that need no Mac (`./scripts/test-research.sh --portable`), and after a merge
that changes the C core `message-speed.yml` plays simulated conversations between two phones and
fails if messages got clearly slower or were lost (a held phone may still lose some long ones).

`.github/workflows/mac-gates.yml` runs the gates that need macOS on standard `macos-15` runners
(3 cores, 7 GB), when the sources, tests, examples, scripts or `scratch/` change. At most five
macOS jobs run at once for the account, so work that can run on Linux belongs there:

| CI job | Local command | When |
| --- | --- | --- |
| swift-test | `./scripts/test-package.sh --mac-only` | pull requests |
| swift-test | `./scripts/test-package.sh` | `main`, or by hand |
| sanitizers | `./scripts/test-sanitizers.sh --apple-only` | pull requests |
| sanitizers | `./scripts/test-sanitizers.sh address`, `./scripts/test-sanitizers.sh thread --apple-only` | `main`, or by hand |
| research | `./scripts/test-research.sh --mac-only`, then `./scripts/test-accelerate.sh` | pull requests |
| research | `swift build --build-tests`: compile all tests, run none | pull requests that change tests, `Package.swift` or this workflow |
| research | `./scripts/test-research.sh`, then `./scripts/test-accelerate.sh` | `main`, or by hand |

The Swift library imports CryptoKit and Accelerate, which do not exist on Linux, so there the
package's test target leaves out the files `Package.swift` lists in `appleOnlyTests`. Add a new
test file to that list only if it needs an Apple framework or the `Cyrinx` module. Compiling every
test file takes minutes, so `--apple-only`, `--mac-only` and `test-accelerate.sh` compile only the files
`Package.swift` lists for them; a helper one of them newly needs goes in `sharedTestSupport`. A
test of the C core that depends on the platform itself, such as its number formatting, allocator or
threads, also goes in `macCoreTests`, so that a pull request runs it on a Mac as well.

To try a release without publishing it, start the `release-rehearsal` workflow by hand
([docs/RELEASING.md](docs/RELEASING.md)).

**Not run by any CI; run these locally before merging a change they cover:**

- `./scripts/check-api-inventory.sh` without `--structural-only` (part of `./scripts/check.sh`): it
  compares the inventory with the surface extracted by the pinned Apple toolchain.
- `./scripts/test-research.sh --retained`: it needs bench recordings kept outside the repository.
- `.venv/bin/python scripts/check-x86-32.py --host <linux host>`: runs the decoder in a 32-bit x86
  container on a Linux machine with Docker reached over ssh; not yet wired into CI.
- Anything that needs a phone, a microphone or a speaker.

## Pull requests

- Branch from `main`; open a PR early as a tracking PR.
- Use merge commits (no squash) to preserve commit history.
- Reference the relevant issue / `docs/PUBLICATION.md` stage.
- Add a changelog entry as a new file in [changelog.d](changelog.d/README.md); do not add it to
  `CHANGELOG.md`, where pull requests conflict with each other.

## License

By contributing, you agree that your contributions are licensed under the
Apache License 2.0 (see [LICENSE](LICENSE)).
