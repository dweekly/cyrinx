#!/usr/bin/env bash
# Run one Gradle gate through step.sh, and run it again (at most twice more) only when it failed
# because a repository answered "not found" or failed in transit for an artifact. Any other
# failure (compile error, failing test, lint) is returned at once, unretried.
#
# Why: GitHub-hosted runners intermittently get HTTP 404 from Maven Central for artifacts that
# exist (kotlin-stdlib 2.3.0, asm 9.9, protobuf-java 3.25.5, ...). Gradle reports a 404 as
# "Could not find" / "plugin was not found", the same words it uses for a real typo, and the
# Gradle Plugin Portal answers those artifacts with a 303 redirect to Maven Central, so one bad
# answer from Central fails every repository in the list. A dependency that is really missing
# fails every attempt, so this cannot turn a real resolution error green; each retry prints a
# warning annotation naming the URLs reported missing, so a retried run is visible.
#
#   scripts/ci/gradle-retry.sh <name> ./gradlew [arguments...]
set -euo pipefail

if [ "$#" -lt 2 ]; then
    echo "usage: $0 <name> ./gradlew [arguments...]" >&2
    exit 2
fi
name="$1"
shift
here="$(cd "$(dirname "$0")" && pwd)"
logs="${CYRINX_CI_LOGS:-$(cd "$here/../.." && pwd)/artifacts/ci-logs}"
attempts="${CYRINX_GRADLE_ATTEMPTS:-3}"

# What a repository miss or a transport failure looks like in Gradle's failure report.
transient='> Could not find [^ ]+\.$|was not found in any of the following sources|could not resolve plugin artifact|Could not (GET|HEAD) .https?://|Received status code (408|429|5[0-9][0-9])|Read timed out|Connect to [^ ]+ failed|Remote host terminated the handshake'

attempt=1
log_name="$name"
extra=()
while :; do
    set +e
    "$here/step.sh" "$log_name" "$@" ${extra[@]+"${extra[@]}"}
    status=$?
    set -e
    if [ "$status" -eq 0 ]; then
        exit 0
    fi
    if [ "$attempt" -ge "$attempts" ] || ! grep -qE "$transient" "$logs/$log_name.log"; then
        exit "$status"
    fi
    missing=$(grep -oE 'https?://[^ ]+\.(pom|module|jar)' "$logs/$log_name.log" | sort -u | head -5 | tr '\n' ' ')
    echo "::warning title=$name: dependency resolution failed, retrying::attempt $attempt of $attempts" \
        "failed resolving artifacts from a repository; retrying with --refresh-dependencies." \
        "First URLs reported: ${missing:-none listed}"
    # A configuration-cache entry stored by the failed attempt must not be reused.
    rm -rf .gradle/configuration-cache
    sleep $((30 * attempt))
    attempt=$((attempt + 1))
    log_name="$name-attempt$attempt"
    # Gradle remembers a missing module between builds; make the retry ask the repositories again.
    extra=(--refresh-dependencies)
done
