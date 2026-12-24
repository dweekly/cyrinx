#!/usr/bin/env bash
# Install and use the pinned Linux x86_64 toolchains the CI gates use, without root. On arm64 only
# `swift` is pinned.
#
#   scripts/ci/toolchain.sh install <component>...   install into $CYRINX_TOOLCHAIN_DIR
#   scripts/ci/toolchain.sh github <component>...    install into a fresh $RUNNER_TEMP/cyrinx-tools,
#                                                    then add to $GITHUB_PATH/$GITHUB_ENV
#   scripts/ci/toolchain.sh shell <component>...     install, then print `export` lines for eval
#   scripts/ci/toolchain.sh versions <component>...  print the version of each installed tool
#
# Components:
#   swift    Swift 6.4.2, which also provides clang 21
#   static   swift-format 604.0.0 (built from source with that Swift, because the toolchain's own
#            swift-format reports 6.4.2, not the 604.0.0 scripts/swift-format-version.sh pins),
#            SwiftLint, ShellCheck, ripgrep. Name it after `swift` (see main).
#   jdk      Temurin 21, for the batch replay's JNI lane
#   kotlin   the Kotlin compiler, for the batch replay
#   android  the Android SDK pieces below, plus the JDKs the Gradle builds ask for: JetBrains
#            Runtime 21 (gradle/gradle-daemon-jvm.properties) and Temurin 17 (the chat consumer
#            check). CYRINX_GRADLE_JDKS lists all three for org.gradle.java.installations.paths.
#
# Every archive is checked against the SHA-256 below before it is unpacked, every time, including
# an archive already in the download directory ($CYRINX_DOWNLOAD_DIR, default
# ~/.cache/cyrinx-ci/downloads, which the CI workflow restores with actions/cache): a cached
# archive that does not match its pin is discarded and downloaded again, so nothing unverified is
# ever unpacked. The digests were recorded from the publishers' files on 2026-11-30 (Temurin's
# match Adoptium's API; JetBrains Runtime's matches its published SHA-512). Android SDK packages
# are fetched by sdkmanager on every install, which checks Google's digests; each package's
# revision is pinned below and checked after install. The unpacked SDK is never cached, because
# it could not be checked again by digest.
#
# Unpacked tools go to $CYRINX_TOOLCHAIN_DIR (default ~/.cache/cyrinx-ci/tools), one directory per
# tool and version, each with a <dir>.pin file beside it recording the exact pin (URL and digest,
# or package revisions) it was installed from, written last. `install` and `shell` reuse an entry
# whose pin matches this checkout's and reinstall any other. `github` always installs into a
# directory that did not exist before the call, so a job runs only tools it unpacked itself from
# verified archives, with one exception. Building swift-format takes seven minutes, so the built
# program is kept in $CYRINX_BUILT_DIR (default ~/.cache/cyrinx-ci/built, also restored by the
# workflow), named by the digest of everything it was built from. It has no published digest to
# check it against. It only formats and checks source, in a job with no secrets and a read-only
# token, and GitHub does not let a pull request write a cache that main or another one reads.
set -euo pipefail

TOOLS="${CYRINX_TOOLCHAIN_DIR:-$HOME/.cache/cyrinx-ci/tools}"
DOWNLOADS="${CYRINX_DOWNLOAD_DIR:-$HOME/.cache/cyrinx-ci/downloads}"
BUILT="${CYRINX_BUILT_DIR:-$HOME/.cache/cyrinx-ci/built}"

SWIFT_VERSION="6.4.2"
if [ "$(uname -m)" = aarch64 ]; then
    # Recorded 2026-12-24, after checking the archive's signature against swift.org's release key.
    SWIFT_PLATFORM="ubuntu24.04-aarch64"
    SWIFT_SHA256="307772afcc0b9501faa4797eb4197076facf5768593a0d8d2b83615c95b0040e"
else
    SWIFT_PLATFORM="ubuntu24.04"
    SWIFT_SHA256="2e9ebec040ad459dd89a6d093a02d8314939135104850fae4d5c0f174fb3ba8c"
fi
SWIFT_URL="https://download.swift.org/swift-${SWIFT_VERSION}-release/$(echo "$SWIFT_PLATFORM" | tr -d .)/swift-${SWIFT_VERSION}-RELEASE/swift-${SWIFT_VERSION}-RELEASE-${SWIFT_PLATFORM}.tar.gz"
SWIFT_FORMAT_VERSION="604.0.0"
SWIFT_FORMAT_URL="https://github.com/swiftlang/swift-format/archive/refs/tags/${SWIFT_FORMAT_VERSION}.tar.gz"
SWIFT_FORMAT_SHA256="43f7f4d039dd85733fdb6119dcd29271d08936592ee9904840f0fd743b061894"
# The 604.0.0 source has no Package.resolved and its manifest takes version ranges, so the build
# uses this one (resolved 2026-12-02: swift-syntax 604.0.0, swift-argument-parser 1.8.2,
# swift-markdown 0.9.0, swift-cmark 0.9.0) and may not resolve anything else.
SWIFT_FORMAT_RESOLVED="$(cd "$(dirname "$0")" && pwd)/swift-format-${SWIFT_FORMAT_VERSION}.Package.resolved"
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
JDK17_VERSION="17.0.21.1+2"
JDK17_URL="https://github.com/adoptium/temurin17-binaries/releases/download/jdk-17.0.21.1%2B2/OpenJDK17U-jdk_x64_linux_hotspot_17.0.21.1_2.tar.gz"
JDK17_SHA256="0b0ac5eab6db6abaec68c9913bcddb31321e5da411c45073d520d9c125e6f7b4"
JBR_VERSION="21.0.11-b1163.125"
JBR_URL="https://cache-redirector.jetbrains.com/intellij-jbr/jbrsdk-21.0.11-linux-x64-b1163.125.tar.gz"
JBR_SHA256="255e47175863ed7be108da3eae3133e8f1a78eff47f938d447acec11a5556b14"
KOTLIN_VERSION="2.4.21"
KOTLIN_URL="https://github.com/JetBrains/kotlin/releases/download/v${KOTLIN_VERSION}/kotlin-compiler-${KOTLIN_VERSION}.zip"
KOTLIN_SHA256="7cc140e76daf416a0424a5557f99afd7ca89ebd463ea1101261e3e01c33e75cd"
# Command-line tools 21.0, the newest whose sdkmanager is the self-contained Java tool: from 22.0
# on, sdkmanager hands off to an "Android CLI" that it downloads, unpinned, from a "latest" URL.
ANDROID_TOOLS_BUILD="15641748"
ANDROID_TOOLS_URL="https://dl.google.com/android/repository/commandlinetools-linux-${ANDROID_TOOLS_BUILD}_latest.zip"
ANDROID_TOOLS_SHA256="a66d5ef0238fc0162e9c1446602ce0dd41702d4dd7a94d2ce42d12b7f80baf7e"
# package=revision. The NDK, CMake and build tools 37.0.0 are the versions
# scripts/check-abi-layout.py and Tests/BatchReplay/README.md name; android-37.0 is the apps'
# compileSdk; build tools 36.0.0 are the Android Gradle plugin's default, which it would otherwise
# try to download into the read-only SDK. sdkmanager installs only a package's newest revision, so
# when Google publishes a new one, install fails here until the pin is updated.
ANDROID_PACKAGES=("platform-tools=37.0.3" "platforms;android-37.0=2" "build-tools;36.0.0=36.0.0"
    "build-tools;37.0.0=37.0.0" "ndk;27.2.12479018=27.2.12479018" "cmake;4.1.2=4.1.2")

fail() {
    echo "error: $*" >&2
    exit 1
}

# Directory of each entry, and the pin it must have been installed from.
swift_dir() { echo "$TOOLS/swift-$SWIFT_VERSION"; }
swift_bin() { echo "$(swift_dir)/swift-$SWIFT_VERSION-RELEASE-$SWIFT_PLATFORM/usr/bin"; }
format_dir() { echo "$TOOLS/swift-format-$SWIFT_FORMAT_VERSION"; }
format_bin() { echo "$(format_dir)/swift-format-$SWIFT_FORMAT_VERSION/.build/release/swift-format"; }
static_dir() { echo "$TOOLS/static-bin"; }
jdk_dir() { echo "$TOOLS/jdk-$JDK_VERSION"; }
jdk_home() { echo "$(jdk_dir)/jdk-$JDK_VERSION"; }
jdk17_home() { echo "$TOOLS/jdk-$JDK17_VERSION/jdk-$JDK17_VERSION"; }
jbr_home() { echo "$TOOLS/jbr-$JBR_VERSION/jbrsdk-21.0.11-linux-x64-b1163.125"; }
kotlin_dir() { echo "$TOOLS/kotlin-$KOTLIN_VERSION"; }
android_dir() { echo "$TOOLS/android-sdk-$ANDROID_TOOLS_BUILD"; }

format_pin() { echo "$SWIFT_FORMAT_URL $SWIFT_FORMAT_SHA256 $(sha256sum <"$SWIFT_FORMAT_RESOLVED" | cut -c1-64) built with $SWIFT_URL $SWIFT_SHA256"; }
static_pin() { echo "links to $(format_pin) $SWIFTLINT_SHA256 $SHELLCHECK_SHA256 $RIPGREP_SHA256"; }
android_pin() { echo "$ANDROID_TOOLS_URL $ANDROID_TOOLS_SHA256 ${ANDROID_PACKAGES[*]}"; }

# current <directory> <pin>: installed from exactly this pin.
current() {
    [ -f "$1.pin" ] && [ "$(cat "$1.pin")" = "$2" ]
}

# seal <directory> <pin>: record the pin, which marks the entry complete.
seal() {
    echo "$2" >"$1.pin.tmp"
    mv "$1.pin.tmp" "$1.pin"
}

# fetch <url> <sha256>: print the path of a copy of <url> in $DOWNLOADS that matches <sha256>,
# checking a copy already there and downloading one if it is missing or does not match.
fetch() {
    local url="$1" sum="$2" file
    mkdir -p "$DOWNLOADS"
    file="$DOWNLOADS/$sum-$(basename "${url%%\?*}")"
    if [ -f "$file" ]; then
        if echo "$sum  $file" | sha256sum --check --status; then
            echo "verified cached $(basename "$file")" >&2
            echo "$file"
            return 0
        fi
        echo "warning: cached $file does not match its pinned SHA-256; downloading it again" >&2
        rm -f "$file"
    fi
    echo "downloading $url" >&2
    curl --fail --location --silent --show-error --retry 3 --output "$file.part" "$url"
    if ! echo "$sum  $file.part" | sha256sum --check --status; then
        sha256sum "$file.part" >&2
        rm -f "$file.part"
        fail "$url does not match its pinned SHA-256 $sum"
    fi
    mv "$file.part" "$file"
    echo "verified downloaded $(basename "$file")" >&2
    echo "$file"
}

# unpack <directory> <url> <sha256>: replace <directory> with the verified archive's contents.
unpack() {
    local dir="$1" archive
    archive="$(fetch "$2" "$3")"
    rm -rf "$dir" "$dir.tmp" "$dir.pin"
    mkdir -p "$dir.tmp"
    echo "unpacking $(basename "$dir")" >&2
    case "$archive" in
    *.zip) unzip -q "$archive" -d "$dir.tmp" ;;
    *.tar.xz) tar --extract --xz --file "$archive" --directory "$dir.tmp" ;;
    *) tar --extract --gzip --file "$archive" --directory "$dir.tmp" ;;
    esac
    mv "$dir.tmp" "$dir"
}

# archive <directory> <url> <sha256>: install a plain archive entry unless it is current.
archive() {
    current "$1" "$2 $3" && return 0
    unpack "$1" "$2" "$3"
    seal "$1" "$2 $3"
}

install_swift() { archive "$(swift_dir)" "$SWIFT_URL" "$SWIFT_SHA256"; }
install_jdk() { archive "$(jdk_dir)" "$JDK_URL" "$JDK_SHA256"; }
install_kotlin() { archive "$(kotlin_dir)" "$KOTLIN_URL" "$KOTLIN_SHA256"; }

install_static() {
    local bin built
    install_swift
    if ! current "$(format_dir)" "$(format_pin)"; then
        built="$BUILT/swift-format-$(format_pin | sha256sum | cut -c1-64)"
        # It loads the Swift libraries by path, so run it before trusting that it works here.
        if [ -x "$built" ] && [ "$("$built" --version 2>/dev/null)" = "$SWIFT_FORMAT_VERSION" ]; then
            echo "reusing the built swift-format $SWIFT_FORMAT_VERSION" >&2
            rm -rf "$(format_dir)" "$(format_dir).pin"
            mkdir -p "$(dirname "$(format_bin)")"
            cp "$built" "$(format_bin)"
        else
            unpack "$(format_dir)" "$SWIFT_FORMAT_URL" "$SWIFT_FORMAT_SHA256"
            echo "building swift-format $SWIFT_FORMAT_VERSION" >&2
            cp "$SWIFT_FORMAT_RESOLVED" "$(format_dir)/swift-format-$SWIFT_FORMAT_VERSION/Package.resolved"
            (cd "$(format_dir)/swift-format-$SWIFT_FORMAT_VERSION" &&
                PATH="$(swift_bin):$PATH" swift build -c release --product swift-format \
                    --only-use-versions-from-resolved-file --disable-experimental-prebuilts >&2)
            mkdir -p "$BUILT"
            cp "$(format_bin)" "$built.tmp"
            mv "$built.tmp" "$built"
        fi
        seal "$(format_dir)" "$(format_pin)"
    fi
    archive "$TOOLS/swiftlint-$SWIFTLINT_VERSION" "$SWIFTLINT_URL" "$SWIFTLINT_SHA256"
    archive "$TOOLS/shellcheck-$SHELLCHECK_VERSION" "$SHELLCHECK_URL" "$SHELLCHECK_SHA256"
    archive "$TOOLS/ripgrep-$RIPGREP_VERSION" "$RIPGREP_URL" "$RIPGREP_SHA256"
    # One directory of links, so PATH names exactly these binaries and nothing else beside them.
    bin="$(static_dir)"
    current "$bin" "$(static_pin)" && return 0
    rm -rf "$bin"
    mkdir -p "$bin"
    ln -s "$(format_bin)" "$bin/swift-format"
    ln -s "$TOOLS/swiftlint-$SWIFTLINT_VERSION/swiftlint" "$bin/swiftlint"
    ln -s "$TOOLS/shellcheck-$SHELLCHECK_VERSION/shellcheck-v$SHELLCHECK_VERSION/shellcheck" "$bin/shellcheck"
    ln -s "$TOOLS/ripgrep-$RIPGREP_VERSION/ripgrep-$RIPGREP_VERSION-x86_64-unknown-linux-musl/rg" "$bin/rg"
    seal "$bin" "$(static_pin)"
}

# sdk_packages <sdk> <name>...: install SDK packages. A download from Google now and then arrives
# damaged; sdkmanager then fails without trying again, but keeps the packages that did install.
sdk_packages() {
    local sdk="$1" try
    shift
    for try in 1 2 3; do
        JAVA_HOME="$(jdk_home)" "$sdk/cmdline-tools/latest/bin/sdkmanager" --sdk_root="$sdk" "$@" >&2 &&
            return 0
        echo "warning: sdkmanager failed (try $try of 3)" >&2
        rm -rf "$sdk/.temp"
    done
    fail "sdkmanager could not install $*"
}

install_android() {
    local sdk spec package revision installed
    local names=()
    install_jdk
    archive "$TOOLS/jdk-$JDK17_VERSION" "$JDK17_URL" "$JDK17_SHA256"
    archive "$TOOLS/jbr-$JBR_VERSION" "$JBR_URL" "$JBR_SHA256"
    sdk="$(android_dir)"
    current "$sdk" "$(android_pin)" && return 0
    rm -rf "$sdk" "$sdk.pin"
    unpack "$sdk/cmdline-tools/download" "$ANDROID_TOOLS_URL" "$ANDROID_TOOLS_SHA256"
    mv "$sdk/cmdline-tools/download/cmdline-tools" "$sdk/cmdline-tools/latest"
    rm -rf "$sdk/cmdline-tools/download"
    for spec in "${ANDROID_PACKAGES[@]}"; do names+=("${spec%=*}"); done
    echo "installing Android SDK packages: ${names[*]}" >&2
    # Accept the SDK licenses, as the hosted runner images do, then install.
    (yes || true) | JAVA_HOME="$(jdk_home)" "$sdk/cmdline-tools/latest/bin/sdkmanager" --sdk_root="$sdk" \
        --licenses >/dev/null
    sdk_packages "$sdk" "${names[@]}"
    for spec in "${ANDROID_PACKAGES[@]}"; do
        package="${spec%=*}"
        revision="${spec##*=}"
        installed="$(sed -n 's/^Pkg\.Revision *= *//p' "$sdk/${package//;//}/source.properties" 2>/dev/null)"
        [ "$installed" = "$revision" ] ||
            fail "sdkmanager installed $package revision '${installed:-none}', pinned $revision"
    done
    seal "$sdk" "$(android_pin)"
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
    local spec
    case "$1" in
    swift)
        "$(swift_bin)/swift" --version 2>&1
        "$(swift_bin)/clang" --version | head -n 1
        ;;
    static)
        echo "swift-format $("$(static_dir)/swift-format" --version)"
        echo "swiftlint $("$(static_dir)/swiftlint" version)"
        "$(static_dir)/shellcheck" --version | sed -n 2p | sed 's/^/shellcheck /'
        "$(static_dir)/rg" --version | head -n 1
        ;;
    jdk) "$(jdk_home)/bin/java" -version 2>&1 ;;
    kotlin) "$(kotlin_dir)/kotlinc/bin/kotlinc" -version 2>&1 | tail -n 1 ;;
    android)
        "$(jbr_home)/bin/java" -version 2>&1 | tail -n 1
        "$(jdk17_home)/bin/java" -version 2>&1 | tail -n 1
        for spec in "${ANDROID_PACKAGES[@]}"; do
            echo "${spec%=*} revision $(sed -n 's/^Pkg\.Revision *= *//p' \
                "$(android_dir)/$(echo "${spec%=*}" | tr ';' '/')/source.properties")"
        done
        ;;
    *) fail "unknown component $1" ;;
    esac
}

main() {
    local mode="${1:-}" component
    shift || true
    case "$mode" in
    install | github | shell | versions) ;;
    *)
        echo "usage: $0 install|github|shell|versions <swift|static|jdk|kotlin|android>..." >&2
        exit 2
        ;;
    esac
    case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) ;;
    Linux-aarch64) [ "$*" = swift ] || fail "on Linux arm64 only swift is pinned" ;;
    *) fail "these pins are for Linux; on macOS use the tools CONTRIBUTING.md names" ;;
    esac
    if [ "$mode" = github ]; then
        : "${GITHUB_PATH:?not running under GitHub Actions}"
        TOOLS="${RUNNER_TEMP:?not running under GitHub Actions}/cyrinx-tools"
        [ ! -e "$TOOLS" ] || fail "$TOOLS already exists; a job installs its tools once, into a fresh directory"
        # Later steps (`versions`) find the same directory.
        emit github CYRINX_TOOLCHAIN_DIR "$TOOLS"
    fi
    for component in "$@"; do
        case "$component" in
        swift | static | jdk | kotlin | android) ;;
        *) fail "unknown component $component" ;;
        esac
    done
    [ "$mode" = versions ] || mkdir -p "$TOOLS"
    # A directory added later comes first on PATH, under GitHub Actions and with `shell` alike, so
    # name `static` after `swift`: its swift-format 604.0.0 must shadow the toolchain's own.
    for component in "$@"; do
        if [ "$mode" = versions ]; then
            versions "$component"
            continue
        fi
        "install_$component"
        [ "$mode" = install ] && continue
        case "$component" in
        swift) emit "$mode" path "$(swift_bin)" ;;
        static) emit "$mode" path "$(static_dir)" ;;
        jdk)
            emit "$mode" JAVA_HOME "$(jdk_home)"
            emit "$mode" path "$(jdk_home)/bin"
            ;;
        kotlin) emit "$mode" KOTLINC "$(kotlin_dir)/kotlinc/bin/kotlinc" ;;
        android)
            emit "$mode" ANDROID_HOME "$(android_dir)"
            emit "$mode" ANDROID_SDK_ROOT "$(android_dir)"
            emit "$mode" ANDROID_NDK_HOME "$(android_dir)/ndk/27.2.12479018"
            emit "$mode" CYRINX_GRADLE_JDKS "$(jbr_home),$(jdk17_home),$(jdk_home)"
            ;;
        esac
    done
}

main "$@"
