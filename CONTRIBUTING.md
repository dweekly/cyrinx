# Contributing to Cyrinx

Thanks for your interest. Cyrinx is a research prototype exploring
data-over-sound for close-range desktop-to-phone links; see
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
- **Cross-implementation parity.** The DSP has Python, Swift, Kotlin, and (in
  progress) portable-C implementations. Changes to one should be checked against
  the golden vectors so the others stay in agreement.

## Development

```bash
swift test            # Swift + C unit tests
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

## Continuous integration

`.github/workflows/trogdor-gates.yml` runs the Linux gates on a self-hosted runner on the
maintainer's Linux server (labels `self-hosted, Linux, X64, trogdor, cyrinx`). It runs on every
push to a branch of this repository and on demand; it has no `pull_request` trigger. A pull
request from a branch here shows the checks of its head commit; a pull request from a fork shows
none, and a maintainer runs the gates on a branch of their own before merging it.

That trigger choice alone does not keep fork code off the runner. A runner registered to this
public repository serves any workflow that asks for its labels, and a pull request's workflows,
including ones the pull request itself adds or edits, run from the pull request. The admission
control is GitHub's approval of workflow runs for pull requests from outside collaborators
(Settings, Actions, General). Whether that is enough to register the runner at all is the
owner's decision; until the runner is registered, these jobs wait in the queue.

Every tool version is pinned in `scripts/ci/toolchain.sh`, which checks each download against a
SHA-256. On the runner the tools are installed once by a separate user and the jobs can only read
them; each job checks that, and that the files match the manifests written at install time.

Each CI step and its local equivalent, from the repository root:

| CI job | Step | Local command |
| --- | --- | --- |
| static | Claims gate | `./scripts/check-claims.sh --self-test && ./scripts/check-claims.sh` |
| static | Format and KISS FFT integrity | `./scripts/format-check.sh` |
| static | SwiftLint baseline, ShellCheck | `./scripts/lint.sh` |
| static | API inventory checker | `./scripts/check-api-inventory.sh --test && ./scripts/check-api-inventory.sh --structural-only` |
| static | Documentation links | `.venv/bin/python scripts/check-doc-links.py --self-test && .venv/bin/python scripts/check-doc-links.py` |
| static | Skipped-test detector | `.venv/bin/python scripts/ci/check-test-results.py --self-test` |
| c-core | Batch replay: C (KISS FFT, and again under ASan/UBSan), Swift `BatchPHY`, Kotlin/JNI | `.venv/bin/python scripts/check-batch-replay.py --digital-only` |
| c-core | Replay negative controls | `.venv/bin/python Tests/BatchReplay/check-mask-order.py`, `check-manifest-validation.py`, `check-negative-controls.py` (same directory) |
| c-core | C layout on four Android ABIs (NDK 27.2) | `.venv/bin/python scripts/check-abi-layout.py` |
| android | Chat envelope oracle | `.venv/bin/python Apps/Chat/fixtures/tools/generate_golden.py --self-test` |
| android | Chat Gradle | `cd Apps/Chat/android && ./gradlew --no-daemon check :app:testDebugUnitTest :app:assembleDebug` |
| android | HIL Gradle | `cd Apps/HIL/android && ./gradlew --no-daemon testDebugUnitTest assembleDebug` |
| android | No skipped tests | `.venv/bin/python scripts/ci/check-test-results.py junit <module>/build/test-results` |
| chatkit-swift | CyrinxChatKit on Linux | `swift test --package-path Apps/Chat/CyrinxChatKit -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors` |

On Linux x86_64, `eval "$(scripts/ci/toolchain.sh shell swift static jdk kotlin android)"` installs
the same pinned tools under `~/.cache/cyrinx-ci` and puts them on `PATH`; `.venv/bin/pip install
-r scripts/ci/requirements.txt` adds the pinned clang-format. On macOS use the tools named above.

Two older workflows still use GitHub-hosted runners: `batch-replay.yml` replays the fixtures on
macOS with both FFT backends when the C core or the replay changes, and `chat-c3-28.yml` covers
the chat apps, including a Swift 6.0 compatibility lane and the macOS chat app suites.

**Not run by any CI; run these locally on macOS before merging a change they cover:**

- `./scripts/check.sh` as a whole, in particular `swift test` for the root package. The library
  imports CryptoKit and Accelerate, which do not exist on Linux, so the Swift and XCTest suites
  and the Accelerate FFT backend run only on macOS.
- `./scripts/check-api-inventory.sh` without `--structural-only`: it compares the inventory with
  the surface extracted by the pinned Apple toolchain.
- `./scripts/test-sanitizers.sh` (ASan and TSan over the Swift and C test suite).
- `./scripts/test-accelerate.sh`.
- `./scripts/test-research.sh`: the research suites build macOS dynamic libraries.
- `.venv/bin/python scripts/check-x86-32.py --host <linux host>`: needs Docker on the Linux host,
  which the CI user is not given.
- Anything that needs a phone, a microphone or a speaker.

The runner is set up by the repository owner with
`ssh -t trogdor sudo /bin/bash <checkout>/scripts/ci/register-trogdor-runner.sh`. After a pin in
`scripts/ci/toolchain.sh` changes, jobs fail at their tool-verification step, naming that
command, until the owner runs it again.

## Pull requests

- Branch from `main`; open a PR early as a tracking PR.
- Use merge commits (no squash) to preserve commit history.
- Reference the relevant issue / `docs/PUBLICATION.md` stage.

## License

By contributing, you agree that your contributions are licensed under the
Apache License 2.0 (see [LICENSE](LICENSE)).
