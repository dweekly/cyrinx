#!/usr/bin/env bash
# Install the pinned Linux x86_64 toolchains the CI gates use, without root.
#
#   scripts/ci/toolchain.sh github <component>...  install, then add to $GITHUB_PATH/$GITHUB_ENV
#   scripts/ci/toolchain.sh shell <component>...   install, then print `export` lines for eval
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
# version, and are reused once complete. A version change installs beside the old one.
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
# The NDK, CMake and build tools are the versions scripts/check-abi-layout.py and
# Tests/BatchReplay/README.md name; android-37.0 is the apps' compileSdk.
ANDROID_PACKAGES=("platform-tools" "platforms;android-37.0" "build-tools;37.0.0" "ndk;27.2.12479018"
    "cmake;4.1.2")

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
    github | shell | versions) ;;
    *)
        echo "usage: $0 github|shell|versions <swift|static|jdk|kotlin|android>..." >&2
        exit 2
        ;;
    esac
    if [ "$(uname -s)-$(uname -m)" != "Linux-x86_64" ]; then
        echo "error: these pins are for Linux x86_64; on macOS use the tools CONTRIBUTING.md names" >&2
        exit 2
    fi
    [ "$mode" = github ] && : "${GITHUB_PATH:?not running under GitHub Actions}"
    mkdir -p "$TOOLS"
    for component in "$@"; do
        if [ "$mode" = versions ]; then
            versions "$component"
            continue
        fi
        case "$component" in
        swift)
            install_swift
            emit "$mode" path "$(swift_dir)"
            ;;
        static)
            install_static
            emit "$mode" path "$(static_dir)"
            ;;
        jdk)
            install_jdk
            emit "$mode" JAVA_HOME "$(jdk_dir)"
            emit "$mode" path "$(jdk_dir)/bin"
            ;;
        kotlin)
            install_kotlin
            emit "$mode" KOTLINC "$(kotlin_dir)/bin/kotlinc"
            ;;
        android)
            install_android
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
