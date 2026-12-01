#!/usr/bin/env bash
# Register this repository's self-hosted GitHub Actions runner on trogdor. Run once, as root:
#
#   ssh -t trogdor sudo /bin/bash /path/to/register-trogdor-runner.sh
#
# It follows the layout of trogdor's medcorder-ci runner: a dedicated system user with no login
# shell and no extra groups (no sudo, no docker), its home under /mnt/data, and one systemd
# service per runner. Everything else the CI jobs need is installed by that user, without root,
# by scripts/ci/toolchain.sh.
#
# The script asks for a registration token and reads it without echoing it. Get one on a machine
# where gh is signed in as a repository admin (it is valid for one hour):
#
#   gh api -X POST repos/dweekly/cyrinx/actions/runners/registration-token --jq .token
#
# The token is passed to config.sh on its command line, as GitHub documents, and is not written
# to disk. Running the script again after a successful registration changes nothing.
set -euo pipefail

readonly CI_USER="cyrinx-ci"
readonly CI_HOME="/mnt/data/cyrinx-ci"
readonly RUNNER_DIR="$CI_HOME/runner"
readonly RUNNER_NAME="trogdor-cyrinx"
readonly RUNNER_LABELS="trogdor,cyrinx"
readonly REPO_URL="https://github.com/dweekly/cyrinx"
readonly RUNNER_VERSION="2.338.2"
readonly RUNNER_SHA256="baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40"
readonly RUNNER_URL="https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz"

if [ "$(id -u)" -ne 0 ]; then
    echo "run as root: sudo /bin/bash $0" >&2
    exit 1
fi

if ! id "$CI_USER" >/dev/null 2>&1; then
    /usr/sbin/useradd --system --create-home --home-dir "$CI_HOME" --shell /usr/sbin/nologin \
        --comment "GitHub Actions runner for dweekly/cyrinx" "$CI_USER"
fi
/usr/bin/chmod 750 "$CI_HOME"

if [ -f "$RUNNER_DIR/.runner" ]; then
    echo "a runner is already configured in $RUNNER_DIR; leaving it as it is"
else
    /usr/bin/install -d -o "$CI_USER" -g "$CI_USER" -m 750 "$RUNNER_DIR"
    archive="$(/usr/bin/mktemp)"
    trap '/usr/bin/rm -f "$archive"' EXIT
    /usr/bin/curl --fail --location --silent --show-error --output "$archive" "$RUNNER_URL"
    echo "$RUNNER_SHA256  $archive" | /usr/bin/sha256sum --check --status ||
        { echo "runner archive does not match its pinned SHA-256" >&2; exit 1; }
    /usr/bin/chmod 644 "$archive"
    /usr/sbin/runuser -u "$CI_USER" -- /usr/bin/tar --extract --gzip --file "$archive" --directory "$RUNNER_DIR"

    read -r -s -p "Registration token for $REPO_URL: " token
    echo
    [ -n "$token" ] || { echo "no token given" >&2; exit 1; }
    (cd "$RUNNER_DIR" && /usr/sbin/runuser -u "$CI_USER" -- ./config.sh --unattended \
        --url "$REPO_URL" --token "$token" --name "$RUNNER_NAME" --labels "$RUNNER_LABELS" \
        --work _work --replace)
    unset token
fi

cd "$RUNNER_DIR"
service="$(/usr/bin/cat .service 2>/dev/null || true)"
if [ -z "$service" ] || ! /usr/bin/systemctl list-unit-files "$service" --no-legend | /usr/bin/grep -q .; then
    ./svc.sh install "$CI_USER"
fi
./svc.sh start
/usr/bin/systemctl is-active "$(/usr/bin/cat .service)"
