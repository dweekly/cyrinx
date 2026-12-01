#!/usr/bin/env bash
# Set up this repository's self-hosted GitHub Actions runner on trogdor. Run as root, from a
# checkout of this repository that you trust (it is the source of the toolchain installer):
#
#   ssh -t trogdor sudo /bin/bash <checkout>/scripts/ci/register-trogdor-runner.sh
#
# Run it again after a change to the pins in scripts/ci/toolchain.sh; everything else it does is
# left as it is once done.
#
# Before the first run: this repository is public, and a runner registered to it serves any
# workflow that asks for its labels, including a workflow added or edited by a pull request from a
# fork. The only gate is GitHub's approval of workflow runs for outside contributors' pull
# requests. Decide that this is acceptable first; see "Continuous integration" in CONTRIBUTING.md.
#
# Two system users, both with no login shell and no extra groups (no sudo, no docker), homes under
# /mnt/data as for trogdor's medcorder-ci runner:
#
#   cyrinx-tools  owns the pinned toolchain cache, /mnt/data/cyrinx-tools/cache. Jobs only read
#                 it, and scripts/ci/toolchain.sh refuses to run a job if they could write to it.
#   cyrinx-ci     runs the runner and the jobs, in /mnt/data/cyrinx-ci/runner.
#
# Root runs nothing that either user can write. The runner archive is checked against its pinned
# SHA-256 before it is unpacked; the runner's own config.sh runs as cyrinx-ci; the systemd unit is
# written here, root-owned, and starts the runner as cyrinx-ci (the runner's svc.sh is not used).
# The toolchain installer is copied from this checkout to a root-owned file in a root-owned
# directory (/opt/cyrinx-ci) and run as cyrinx-tools. Root writes nothing inside either service
# user's home: the runner directory is created by cyrinx-ci.
#
# A new runner needs a registration token, which the script reads without echoing. Get one where
# gh is signed in as a repository admin (it is valid for one hour):
#
#   gh api -X POST repos/dweekly/cyrinx/actions/runners/registration-token --jq .token
#
# The token goes to config.sh on its command line, as GitHub documents, and is not written to disk.
set -euo pipefail

readonly CI_USER="cyrinx-ci"
readonly CI_HOME="/mnt/data/cyrinx-ci"
readonly RUNNER_DIR="$CI_HOME/runner"
readonly TOOLS_USER="cyrinx-tools"
readonly TOOLS_HOME="/mnt/data/cyrinx-tools"
readonly INSTALLER_DIR="/opt/cyrinx-ci"
readonly INSTALLER="$INSTALLER_DIR/toolchain.sh"
readonly RUNNER_NAME="trogdor-cyrinx"
readonly RUNNER_LABELS="trogdor,cyrinx"
readonly REPO_URL="https://github.com/dweekly/cyrinx"
readonly RUNNER_VERSION="2.338.2"
readonly RUNNER_SHA256="baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40"
readonly RUNNER_URL="https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz"
readonly UNIT="actions.runner.dweekly-cyrinx.$RUNNER_NAME.service"
SOURCE_DIR="$(cd "$(dirname "$0")" && pwd)"
readonly SOURCE_DIR

if [ "$(id -u)" -ne 0 ]; then
    echo "run as root: sudo /bin/bash $0" >&2
    exit 1
fi

for user_home in "$TOOLS_USER:$TOOLS_HOME" "$CI_USER:$CI_HOME"; do
    user="${user_home%%:*}"
    home="${user_home#*:}"
    if ! /usr/bin/id "$user" >/dev/null 2>&1; then
        /usr/sbin/useradd --system --create-home --home-dir "$home" --shell /usr/sbin/nologin \
            --comment "dweekly/cyrinx CI ($user)" "$user"
    fi
done
# The tools are readable by everyone; the runner's home is private to it.
/usr/bin/chmod 755 "$TOOLS_HOME"
/usr/bin/chmod 750 "$CI_HOME"

# 1. Pinned toolchains, installed by cyrinx-tools from a root-owned copy of the installer.
# The installer's directory is root's, not a service user's, so neither can swap it on a rerun.
/usr/bin/install -d -o root -g root -m 755 "$INSTALLER_DIR"
/usr/bin/install -o root -g root -m 755 "$SOURCE_DIR/toolchain.sh" "$INSTALLER"
/usr/sbin/runuser -u "$TOOLS_USER" -- /usr/bin/env HOME="$TOOLS_HOME" \
    CYRINX_TOOLCHAIN_DIR="$TOOLS_HOME/cache" /bin/bash "$INSTALLER" install swift static jdk kotlin android
/usr/sbin/runuser -u "$TOOLS_USER" -- /usr/bin/chmod -R go-w,go+rX "$TOOLS_HOME/cache"

# 2. The runner, unpacked and configured as cyrinx-ci.
if [ -f "$RUNNER_DIR/.runner" ]; then
    echo "a runner is already configured in $RUNNER_DIR; leaving it as it is"
else
    # Created by cyrinx-ci itself: root writes nothing inside the service user's home.
    /usr/sbin/runuser -u "$CI_USER" -- /usr/bin/mkdir -p -m 750 "$RUNNER_DIR"
    archive="$(/usr/bin/mktemp)"
    trap '/usr/bin/rm -f "$archive"' EXIT
    /usr/bin/curl --fail --location --silent --show-error --output "$archive" "$RUNNER_URL"
    if ! echo "$RUNNER_SHA256  $archive" | /usr/bin/sha256sum --check --status; then
        echo "runner archive does not match its pinned SHA-256; nothing unpacked" >&2
        exit 1
    fi
    /usr/bin/chmod 644 "$archive"
    /usr/sbin/runuser -u "$CI_USER" -- /usr/bin/tar --extract --gzip --file "$archive" --directory "$RUNNER_DIR"

    read -r -s -p "Registration token for $REPO_URL: " token
    echo
    [ -n "$token" ] || { echo "no token given" >&2; exit 1; }
    # The arguments are expanded by the inner shell, so the token is never parsed as shell text.
    # shellcheck disable=SC2016
    /usr/sbin/runuser -u "$CI_USER" -- /bin/bash -c 'cd "$1" && ./config.sh --unattended --url "$2" \
        --token "$3" --name "$4" --labels "$5" --work _work --replace' \
        config "$RUNNER_DIR" "$REPO_URL" "$token" "$RUNNER_NAME" "$RUNNER_LABELS"
    unset token
fi

# 3. A root-owned unit that starts the runner as cyrinx-ci.
/usr/bin/cat >"/etc/systemd/system/$UNIT" <<EOF
[Unit]
Description=GitHub Actions Runner (dweekly/cyrinx $RUNNER_NAME)
After=network.target

[Service]
ExecStart=$RUNNER_DIR/bin/runsvc.sh
User=$CI_USER
WorkingDirectory=$RUNNER_DIR
Environment=CYRINX_TOOLCHAIN_DIR=$TOOLS_HOME/cache
KillMode=process
KillSignal=SIGTERM
TimeoutStopSec=5min

[Install]
WantedBy=multi-user.target
EOF
/usr/bin/chmod 644 "/etc/systemd/system/$UNIT"
/usr/bin/systemctl daemon-reload
/usr/bin/systemctl enable --now "$UNIT"
/usr/bin/systemctl is-active "$UNIT"
