#!/usr/bin/env bash
# Install, verify and use the pinned Linux x86_64 toolchains the CI gates use, without root.
#
#   scripts/ci/toolchain.sh install <component>...   install into $CYRINX_TOOLCHAIN_DIR
#   scripts/ci/toolchain.sh github <component>...    verify only, then add to $GITHUB_PATH/$GITHUB_ENV
#   scripts/ci/toolchain.sh shell <component>...     install, then print `export` lines for eval
#   scripts/ci/toolchain.sh versions <component>...  print the version of each installed tool
#
# Components: swift, static, jdk, kotlin, android. `static` needs `swift`: swift-format is built
# from source with the pinned Swift toolchain, because the toolchain's own swift-format reports
# the toolchain version (6.4.2), not the 604.0.0 that scripts/swift-format-version.sh pins.
#
# Every download is checked against the SHA-256 below before it is unpacked. The digests were
# recorded from the publishers' release files on 2026-11-30. Android SDK packages are fetched by
# sdkmanager, which checks Google's own published digests; their versions are pinned by name.
#
# Installs go to $CYRINX_TOOLCHAIN_DIR (default ~/.cache/cyrinx-ci), one directory per tool and
# version. Each finished directory gets a manifest beside it (<dir>.manifest): the SHA-256 of
# every file and the target of every link in it.
#
# On the CI runner the cache belongs to a separate user (cyrinx-tools) and the job user can only
# read it, so one job cannot change the tools the next job runs. `github` mode never installs. It
# refuses a cache in which the job user can write anything, or whose contents differ from the
# manifests, and says how a missing or changed pin is installed (the owner runs
# scripts/ci/register-trogdor-runner.sh again).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
TOOLS="${CYRINX_TOOLCHAIN_DIR:-$HOME/.cache/cyrinx-ci}"

SWIFT_VERSION="6.4.2"
SWIFT_URL="https://download.swift.org/swift-${SWIFT_VERSION}-release/ubuntu2404/swift-${SWIFT_VERSION}-RELEASE/swift-${SWIFT_VERSION}-RELEASE-ubuntu24.04.tar.gz"
SWIFT_SHA256="2e9ebec040ad459dd89a6d093a02d8314939135104850fae4d5c0f174fb3ba8c"
SWIFT_FORMAT_VERSION="604.0.0"
SWIFT_FORMAT_URL="https://github.com/swiftlang/swift-format/archive/refs/tags/${SWIFT_FORMAT_VERSION}.tar.gz"
SWIFT_FORMAT_SHA256="43f7f4d039dd85733fdb6119dcd29271d08936592ee9904840f0fd743b061894"
SWIFTLINT_VERSION="0.65.1"
SWIFTLINT_URL="https://github.com/realm/SwiftLint/releases/download/${SWIFTLINT_VERSION}/swiftlint_linux_amd64.zip"
SWIFTLINT_SHA256="caeed6f4a679c35539ffaf124f6c4ab4a8416917f7d8796279dc52b74026059d"
SHELLCHECK_VERSION="0.11.0"
SHELLCHECK_URL="https://github.com/koalaman/shellcheck/releases/download/v${SHELLCHECK_VERSION}/shellcheck-v${SHELLCHECK_VERSION}.linux.x86_64.tar.xz"
SHELLCHECK_SHA256="8c3be12b05d5c177a04c29e3c78ce89ac86f1595681cab149b65b97c4e227198"
RIPGREP_VERSION="14.1.1"
RIPGREP_URL="https://github.com/BurntSushi/ripgrep/releases/download/${RIPGREP_VERSION}/ripgrep-${RIPGREP_VERSION}-x86_64-unknown-linux-musl.tar.gz"
RIPGREP_SHA256="4cf9f2741e6c465ffdb7c26f38056a59e2a2544b51f7cc128ef28337eeae4d8e"
JDK_VERSION="21.0.13.1+2"
JDK_URL="https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz"
JDK_SHA256="bb8a93f9ae6e7a693b2b721e85dbeff26ae1a77447985a8d7afcdd9c7cf6222e"
KOTLIN_VERSION="2.4.21"
KOTLIN_URL="https://github.com/JetBrains/kotlin/releases/download/v${KOTLIN_VERSION}/kotlin-compiler-${KOTLIN_VERSION}.zip"
KOTLIN_SHA256="7cc140e76daf416a0424a5557f99afd7ca89ebd463ea1101261e3e01c33e75cd"
ANDROID_TOOLS_BUILD="16111833"
ANDROID_TOOLS_URL="https://dl.google.com/android/repository/commandlinetools-linux-${ANDROID_TOOLS_BUILD}_latest.zip"
ANDROID_TOOLS_SHA256="0877a1d048fe4a24efe2eff536ca4223f7adeb58648bb81909d33c446918cfa8"
# The NDK, CMake and build tools 37.0.0 are the versions scripts/check-abi-layout.py and
# Tests/BatchReplay/README.md name; android-37.0 is the apps' compileSdk; build tools 36.0.0 are
# the Android Gradle plugin's default, which it would otherwise try to download into the
# read-only SDK.
ANDROID_PACKAGES=("platform-tools" "platforms;android-37.0" "build-tools;36.0.0" "build-tools;37.0.0"
    "ndk;27.2.12479018" "cmake;4.1.2")

# fetch <url> <sha256> <destination file>
fetch() {
    local url="$1" sum="$2" out="$3"
    curl --fail --location --silent --show-error --retry 3 --output "$out.part" "$url"
    if ! echo "$sum  $out.part" | sha256sum --check --status; then
        echo "error: $url does not match its pinned SHA-256 $sum" >&2
        sha256sum "$out.part" >&2
        rm -f "$out.part"
        exit 1
    fi
    mv "$out.part" "$out"
}

# install_archive <directory> <url> <sha256>: unpack into <directory> unless already complete.
install_archive() {
    local dir="$1" url="$2" sum="$3" archive
    [ -f "$dir/.complete" ] && return 0
    rm -rf "$dir" "$dir.tmp"
    mkdir -p "$dir.tmp"
    archive="$dir.tmp/$(basename "${url%%\?*}")"
    echo "installing $(basename "$dir") from $url" >&2
    fetch "$url" "$sum" "$archive"
    case "$archive" in
    *.zip) unzip -q "$archive" -d "$dir.tmp" ;;
    *.tar.xz) tar --extract --xz --file "$archive" --directory "$dir.tmp" ;;
    *) tar --extract --gzip --file "$archive" --directory "$dir.tmp" ;;
    esac
    rm -f "$archive"
    touch "$dir.tmp/.complete"
    mv "$dir.tmp" "$dir"
    write_manifest "$dir"
}

swift_dir() { echo "$TOOLS/swift-$SWIFT_VERSION/swift-$SWIFT_VERSION-RELEASE-ubuntu24.04/usr/bin"; }
static_dir() { echo "$TOOLS/static-bin"; }
jdk_dir() { echo "$TOOLS/jdk-$JDK_VERSION/jdk-$JDK_VERSION"; }
kotlin_dir() { echo "$TOOLS/kotlin-$KOTLIN_VERSION/kotlinc"; }
android_dir() { echo "$TOOLS/android-sdk-$ANDROID_TOOLS_BUILD"; }

install_swift() { install_archive "$TOOLS/swift-$SWIFT_VERSION" "$SWIFT_URL" "$SWIFT_SHA256"; }

install_static() {
    local format="$TOOLS/swift-format-$SWIFT_FORMAT_VERSION" bin
    install_swift
    install_archive "$format" "$SWIFT_FORMAT_URL" "$SWIFT_FORMAT_SHA256"
    if [ ! -x "$format/swift-format-$SWIFT_FORMAT_VERSION/.build/release/swift-format" ]; then
        echo "building swift-format $SWIFT_FORMAT_VERSION" >&2
        (cd "$format/swift-format-$SWIFT_FORMAT_VERSION" &&
            PATH="$(swift_dir):$PATH" swift build -c release --product swift-format >&2)
        write_manifest "$format"
    fi
    install_archive "$TOOLS/swiftlint-$SWIFTLINT_VERSION" "$SWIFTLINT_URL" "$SWIFTLINT_SHA256"
    install_archive "$TOOLS/shellcheck-$SHELLCHECK_VERSION" "$SHELLCHECK_URL" "$SHELLCHECK_SHA256"
    install_archive "$TOOLS/ripgrep-$RIPGREP_VERSION" "$RIPGREP_URL" "$RIPGREP_SHA256"
    # One directory of links, so PATH names exactly these binaries and nothing else beside them.
    bin="$(static_dir)"
    mkdir -p "$bin"
    ln -sfn "$format/swift-format-$SWIFT_FORMAT_VERSION/.build/release/swift-format" "$bin/swift-format"
    ln -sfn "$TOOLS/swiftlint-$SWIFTLINT_VERSION/swiftlint" "$bin/swiftlint"
    ln -sfn "$TOOLS/shellcheck-$SHELLCHECK_VERSION/shellcheck-v$SHELLCHECK_VERSION/shellcheck" "$bin/shellcheck"
    ln -sfn "$TOOLS/ripgrep-$RIPGREP_VERSION/ripgrep-$RIPGREP_VERSION-x86_64-unknown-linux-musl/rg" "$bin/rg"
    write_manifest "$bin"
}

install_jdk() { install_archive "$TOOLS/jdk-$JDK_VERSION" "$JDK_URL" "$JDK_SHA256"; }
install_kotlin() { install_archive "$TOOLS/kotlin-$KOTLIN_VERSION" "$KOTLIN_URL" "$KOTLIN_SHA256"; }

install_android() {
    local sdk marker
    install_jdk
    sdk="$(android_dir)"
    marker="$sdk/.packages-$(printf '%s\n' "${ANDROID_PACKAGES[@]}" | sha256sum | cut -c1-16)"
    [ -f "$marker" ] && return 0
    if [ ! -f "$sdk/cmdline-tools/latest/.complete" ]; then
        install_archive "$sdk/cmdline-tools/download" "$ANDROID_TOOLS_URL" "$ANDROID_TOOLS_SHA256"
        rm -rf "$sdk/cmdline-tools/latest"
        mv "$sdk/cmdline-tools/download/cmdline-tools" "$sdk/cmdline-tools/latest"
        touch "$sdk/cmdline-tools/latest/.complete"
        rm -rf "$sdk/cmdline-tools/download"
    fi
    echo "installing Android SDK packages: ${ANDROID_PACKAGES[*]}" >&2
    # Installing a package accepts its license, as the hosted runner images do.
    JAVA_HOME="$(jdk_dir)" "$sdk/cmdline-tools/latest/bin/sdkmanager" --sdk_root="$sdk" "${ANDROID_PACKAGES[@]}" >&2
    for package in "${ANDROID_PACKAGES[@]}"; do
        if [ ! -d "$sdk/${package//;//}" ]; then
            echo "error: sdkmanager did not install $package" >&2
            exit 1
        fi
    done
    touch "$marker"
    write_manifest "$sdk"
}

# manifest_of <directory>: one sorted line per file (its SHA-256) and per link (its target).
manifest_of() {
    (
        cd "$1"
        find . -type f -print0 | xargs -0 -r -n 256 -P "$(nproc)" sha256sum
        find . -type l -printf 'link %p -> %l\n'
    ) | LC_ALL=C sort -k 2
}

write_manifest() {
    manifest_of "$1" >"$1.manifest.tmp"
    mv "$1.manifest.tmp" "$1.manifest"
}

# component_dirs <component>: the cache directories a component uses.
component_dirs() {
    case "$1" in
    swift) echo "$TOOLS/swift-$SWIFT_VERSION" ;;
    static)
        component_dirs swift
        printf '%s\n' "$TOOLS/swift-format-$SWIFT_FORMAT_VERSION" "$TOOLS/swiftlint-$SWIFTLINT_VERSION" \
            "$TOOLS/shellcheck-$SHELLCHECK_VERSION" "$TOOLS/ripgrep-$RIPGREP_VERSION" "$(static_dir)"
        ;;
    jdk) echo "$TOOLS/jdk-$JDK_VERSION" ;;
    kotlin) echo "$TOOLS/kotlin-$KOTLIN_VERSION" ;;
    android)
        component_dirs jdk
        android_dir
        ;;
    *)
        echo "error: unknown component $1" >&2
        exit 2
        ;;
    esac
}

# verify <component>...: the cache is read-only to this user and matches its manifests.
verify() {
    local writable dir
    writable="$(find "$TOOLS" -writable -print -quit)"
    if [ -n "$writable" ]; then
        echo "error: $(id -un) can write $writable; the CI toolchain cache must be read-only to jobs" >&2
        exit 1
    fi
    for dir in $(for component in "$@"; do component_dirs "$component"; done | sort -u); do
        if [ ! -f "$dir.manifest" ]; then
            echo "error: $dir is not installed (no manifest). The owner installs the pins with" >&2
            echo "  ssh -t trogdor sudo /bin/bash <checkout>/scripts/ci/register-trogdor-runner.sh" >&2
            exit 1
        fi
        if ! manifest_of "$dir" | cmp --silent - "$dir.manifest"; then
            echo "error: $dir differs from $dir.manifest" >&2
            manifest_of "$dir" | diff "$dir.manifest" - | head -n 20 >&2 || true
            exit 1
        fi
        echo "verified $dir ($(wc -l <"$dir.manifest") entries)" >&2
    done
}

# emit <mode> <kind> <value>: kind is "path" or NAME for an environment variable.
emit() {
    local mode="$1" kind="$2" value="$3"
    if [ "$mode" = github ]; then
        if [ "$kind" = path ]; then echo "$value" >>"$GITHUB_PATH"; else echo "$kind=$value" >>"$GITHUB_ENV"; fi
    elif [ "$kind" = path ]; then
        # shellcheck disable=SC2016 # $PATH is expanded by the shell that evals this line.
        printf 'export PATH=%q:"$PATH"\n' "$value"
    else
        printf 'export %s=%q\n' "$kind" "$value"
    fi
}

versions() {
    local component="$1"
    case "$component" in
    swift)
        "$(swift_dir)/swift" --version 2>&1
        "$(swift_dir)/clang" --version | head -n 1
        ;;
    static)
        echo "swift-format $("$(static_dir)/swift-format" --version)"
        echo "swiftlint $("$(static_dir)/swiftlint" version)"
        "$(static_dir)/shellcheck" --version | sed -n 2p | sed 's/^/shellcheck /'
        "$(static_dir)/rg" --version | head -n 1
        ;;
    jdk) "$(jdk_dir)/bin/java" -version 2>&1 ;;
    kotlin) "$(kotlin_dir)/bin/kotlinc" -version 2>&1 | tail -n 1 ;;
    android)
        "$(android_dir)/cmdline-tools/latest/bin/sdkmanager" --sdk_root="$(android_dir)" --version 2>/dev/null |
            tail -n 1 | sed 's/^/sdkmanager /'
        for package in "${ANDROID_PACKAGES[@]}"; do
            grep -h '^Pkg.Revision' "$(android_dir)/${package//;//}/source.properties" 2>/dev/null |
                sed "s|^|$package |"
        done
        ;;
    esac
}

main() {
    local mode="${1:-}"
    shift || true
    case "$mode" in
    install | github | shell | versions) ;;
    *)
        echo "usage: $0 install|github|shell|versions <swift|static|jdk|kotlin|android>..." >&2
        exit 2
        ;;
    esac
    if [ "$(uname -s)-$(uname -m)" != "Linux-x86_64" ]; then
        echo "error: these pins are for Linux x86_64; on macOS use the tools CONTRIBUTING.md names" >&2
        exit 2
    fi
    if [ "$mode" = github ]; then
        : "${GITHUB_PATH:?not running under GitHub Actions}"
        verify "$@"
    else
        mkdir -p "$TOOLS"
    fi
    # A directory added later comes first on PATH, under GitHub Actions and with `shell` alike, so
    # name `static` after `swift`: its swift-format 604.0.0 must shadow the toolchain's own.
    for component in "$@"; do
        if [ "$mode" = versions ]; then
            versions "$component"
            continue
        fi
        # github has verified the cache and only emits; install and shell install first.
        if [ "$mode" != github ]; then
            component_dirs "$component" >/dev/null
            "install_$component"
        fi
        [ "$mode" = install ] && continue
        case "$component" in
        swift)
            emit "$mode" path "$(swift_dir)"
            ;;
        static)
            emit "$mode" path "$(static_dir)"
            ;;
        jdk)
            emit "$mode" JAVA_HOME "$(jdk_dir)"
            emit "$mode" path "$(jdk_dir)/bin"
            ;;
        kotlin)
            emit "$mode" KOTLINC "$(kotlin_dir)/bin/kotlinc"
            ;;
        android)
            emit "$mode" ANDROID_HOME "$(android_dir)"
            emit "$mode" ANDROID_SDK_ROOT "$(android_dir)"
            emit "$mode" ANDROID_NDK_HOME "$(android_dir)/ndk/27.2.12479018"
            ;;
        *)
            echo "error: unknown component $component" >&2
            exit 2
            ;;
        esac
    done
}

cd "$ROOT_DIR"
main "$@"
