# Repository Guidelines

## Project Structure & Module Organization

`Sources/Cyrinx` contains the Swift library, acoustic PHY, codecs, simulation, and Apple audio scaffolding. `Sources/CCyrinx` contains the C core and public headers under `Sources/CCyrinx/include/cyrinx`. `Tests/CyrinxTests` holds the deterministic test suites. Runnable Swift Package examples live in `Examples/*`, with target names declared in `Package.swift`. Hardware-in-the-loop assets live under `Apps/HIL`, including the SwiftUI macOS/iOS harness, generated Xcode project inputs, and the Android HIL app under `Apps/HIL/android`. Automation scripts are in `scripts/`; generated build and benchmark outputs belong in `.build/` or `artifacts/`.

## Build, Test, and Development Commands

- `swift build`: compile the Swift package, C target, and executable targets.
- `swift test`: run the deterministic test suites.
- `swift run cyrinx-example-loopback`: run the in-memory transport sample.
- `swift run cyrinx-sim-bench --profile quiet --out artifacts/bench/sim-quiet.json`: write benchmark JSON.
- `./scripts/format.sh`: apply Swift and C formatting.
- `./scripts/format-check.sh`: verify formatting without changing files.
- `./scripts/lint.sh`: run SwiftLint and ShellCheck.
- `./scripts/check.sh`: full local gate: format check, lint, and tests.
- `.venv/bin/python scripts/check-abi-layout.py`: compile the C core's layout assertions for the four Android ABIs.
- `.venv/bin/python scripts/check-x86-32.py --host <linux host>`: run the decoder as a 32-bit x86 program in a container on a Linux machine and compare it with this host.
- `./scripts/test-sanitizers.sh`: run the whole test suite under AddressSanitizer and ThreadSanitizer, after checking that both catch a known defect.
- `./scripts/test-research.sh`: run the research test suites under `scratch/` against decoder libraries built from this checkout, failing on any skipped test. `./scripts/check.sh` does not run them; run this after changing `Sources/CCyrinx` or the Python reference modem.
- `./scripts/hil-generate.sh`: regenerate the HIL Xcode project from `Apps/HIL/project.yml`.
- `cd Apps/HIL/android && ./gradlew assembleDebug`: build the Android HIL app.

## Coding Style & Naming Conventions

Use four-space indentation and keep Swift/C lines near the configured 110-column limit. Follow `.swift-format`, `.swiftlint.yml`, and `.clang-format`; do not hand-format around them. Swift types use `PascalCase`; methods, properties, and test names use `camelCase`. C API symbols use the existing `cyrinx_` / `CYRINX_` prefixes and public declarations belong in the matching `include/cyrinx` header. Keep identifiers ASCII.

## Testing Guidelines

Use Swift Testing (`@Test`, `#expect`, and `#require`) for new deterministic unit,
contract, state-machine, and async integration tests. Keep XCTest for XCUITest,
`XCTMetric` performance tests, snapshot tooling that requires it, and existing
tests until they are deliberately migrated. Do not mix the two frameworks in
one source file. Add tests near the behavior changed, especially for framing,
codecs, ARC state transitions, acoustic round trips, and C/Swift ABI boundaries.
Prefer deterministic in-memory or generated-waveform tests over
hardware-dependent checks. Run `swift test` for focused validation and
`./scripts/check.sh` before opening a PR.

## Commit & Pull Request Guidelines

Recent history uses short imperative commit subjects, for example `Add Android HIL app, ADB automation, and macOS Android HIL CLI`. Keep commits focused and avoid mixing generated artifacts with source edits unless the generation step is the change. PRs should include a concise summary, linked issue if applicable, test commands with results, and screenshots or diagnostic logs for HIL, Android, macOS, or UI-facing changes. Put a changelog entry in a new file under `changelog.d/`, not in `CHANGELOG.md` (see `changelog.d/README.md`).

## Plain English First (Docs & PRs)

Every PR description starts with a `## Plain English summary`: a few sentences a developer new to the project could follow — what changed, why, and what it means for them — with no project dialect (no "promotion gates", "tranches", "identity digests" in the summary). Technical precision goes in a section below the summary, never in place of it.

Every substantial document under `docs/` leads with an `## In plain English` section under the same rule. Plain does not mean loose: summaries must stay inside the claim boundaries enforced by `scripts/check-claims.sh` — say what is measured, built, or planned, and never present planned work as finished.

## Python Development & Environment Rules

- **Use a Virtual Environment (`venv`)**: You must always use a Python virtual environment (`.venv`) for all Python package installations and running any diagnostic/analysis scripts. Do not install Python packages globally or using `--break-system-packages` on the system Python. Always invoke scripts using the `.venv/bin/python` interpreter.

## Agent Tone & Reporting Guidelines

- **Empirical and Analytical Tone**: Maintain a strictly professional, scientific, and empirical tone. Avoid flowery, boasting, or overconfident language (e.g., words like "historic", "flawlessly", "perfectly", "100% correct").
- **Engineering-Focused Analysis**: Focus objectively on engineering data, physical measurements, and system constraints. Proactively document and detail what did not work or fell short of the ideal system behavior, providing precise postmortems with high granularity.

