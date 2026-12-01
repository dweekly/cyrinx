#!/usr/bin/env bash
# Install, verify and use the pinned Linux x86_64 toolchains the CI gates use, without root.
#
#   scripts/ci/toolchain.sh install <component>...   install into $CYRINX_TOOLCHAIN_DIR
#   scripts/ci/toolchain.sh github <component>...    verify only, then add to $GITHUB_PATH/$GITHUB_ENV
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
# Every download is checked against the SHA-256 below before it is unpacked. The digests were
# recorded from the publishers' files on 2026-11-30 (Temurin's match Adoptium's API; JetBrains
# Runtime's matches its published SHA-512). Android SDK packages are fetched by sdkmanager, which
# checks Google's digests; each package's revision is pinned below and checked after install.
#
# Installs go to $CYRINX_TOOLCHAIN_DIR (default ~/.cache/cyrinx-ci), one directory per tool and
# version. A finished directory has two files beside it: <dir>.manifest, the SHA-256 of every file
# and the target of every link in it, and <dir>.pin, the exact pin (URL and digest, or package
# revisions) it was installed from, written last. An entry whose pin or manifest is missing or
# different is reinstalled by `install`, and refused by `github`.
#
# On the CI runner the cache belongs to a separate user (cyrinx-tools) and the job user can only
# read it, so one job cannot change the tools the next job runs. `github` mode never installs: it
# refuses a cache in which the job user can write anything, an entry whose pin differs from this
# checkout's, or one whose files differ from its manifest, and says how the owner installs the
# pins (scripts/ci/register-trogdor-runner.sh, run again).
set -euo pipefail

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
JDK17_VERSION="17.0.21.1+2"
JDK17_URL="https://github.com/adoptium/temurin17-binaries/releases/download/jdk-17.0.21.1%2B2/OpenJDK17U-jdk_x64_linux_hotspot_17.0.21.1_2.tar.gz"
JDK17_SHA256="0b0ac5eab6db6abaec68c9913bcddb31321e5da411c45073d520d9c125e6f7b4"
JBR_VERSION="21.0.11-b1163.125"
JBR_URL="https://cache-redirector.jetbrains.com/intellij-jbr/jbrsdk-21.0.11-linux-x64-b1163.125.tar.gz"
JBR_SHA256="255e47175863ed7be108da3eae3133e8f1a78eff47f938d447acec11a5556b14"
KOTLIN_VERSION="2.4.21"
KOTLIN_URL="https://github.com/JetBrains/kotlin/releases/download/v${KOTLIN_VERSION}/kotlin-compiler-${KOTLIN_VERSION}.zip"
KOTLIN_SHA256="7cc140e76daf416a0424a5557f99afd7ca89ebd463ea1101261e3e01c33e75cd"
ANDROID_TOOLS_BUILD="16111833"
ANDROID_TOOLS_URL="https://dl.google.com/android/repository/commandlinetools-linux-${ANDROID_TOOLS_BUILD}_latest.zip"
ANDROID_TOOLS_SHA256="0877a1d048fe4a24efe2eff536ca4223f7adeb58648bb81909d33c446918cfa8"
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
swift_bin() { echo "$(swift_dir)/swift-$SWIFT_VERSION-RELEASE-ubuntu24.04/usr/bin"; }
format_dir() { echo "$TOOLS/swift-format-$SWIFT_FORMAT_VERSION"; }
format_bin() { echo "$(format_dir)/swift-format-$SWIFT_FORMAT_VERSION/.build/release/swift-format"; }
static_dir() { echo "$TOOLS/static-bin"; }
jdk_dir() { echo "$TOOLS/jdk-$JDK_VERSION"; }
jdk_home() { echo "$(jdk_dir)/jdk-$JDK_VERSION"; }
jdk17_home() { echo "$TOOLS/jdk-$JDK17_VERSION/jdk-$JDK17_VERSION"; }
jbr_home() { echo "$TOOLS/jbr-$JBR_VERSION/jbrsdk-21.0.11-linux-x64-b1163.125"; }
kotlin_dir() { echo "$TOOLS/kotlin-$KOTLIN_VERSION"; }
android_dir() { echo "$TOOLS/android-sdk-$ANDROID_TOOLS_BUILD"; }

format_pin() { echo "$SWIFT_FORMAT_URL $SWIFT_FORMAT_SHA256 built with $SWIFT_URL $SWIFT_SHA256"; }
static_pin() { echo "links to $(format_pin) $SWIFTLINT_SHA256 $SHELLCHECK_SHA256 $RIPGREP_SHA256"; }
android_pin() { echo "$ANDROID_TOOLS_URL $ANDROID_TOOLS_SHA256 ${ANDROID_PACKAGES[*]}"; }

# entries <component>: one "directory<TAB>pin" line per cache entry the component uses.
entries() {
    case "$1" in
    swift) printf '%s\t%s\n' "$(swift_dir)" "$SWIFT_URL $SWIFT_SHA256" ;;
    static)
        entries swift
        printf '%s\t%s\n' "$(format_dir)" "$(format_pin)" \
            "$TOOLS/swiftlint-$SWIFTLINT_VERSION" "$SWIFTLINT_URL $SWIFTLINT_SHA256" \
            "$TOOLS/shellcheck-$SHELLCHECK_VERSION" "$SHELLCHECK_URL $SHELLCHECK_SHA256" \
            "$TOOLS/ripgrep-$RIPGREP_VERSION" "$RIPGREP_URL $RIPGREP_SHA256" \
            "$(static_dir)" "$(static_pin)"
        ;;
    jdk) printf '%s\t%s\n' "$(jdk_dir)" "$JDK_URL $JDK_SHA256" ;;
    kotlin) printf '%s\t%s\n' "$(kotlin_dir)" "$KOTLIN_URL $KOTLIN_SHA256" ;;
    android)
        entries jdk
        printf '%s\t%s\n' "$TOOLS/jdk-$JDK17_VERSION" "$JDK17_URL $JDK17_SHA256" \
            "$TOOLS/jbr-$JBR_VERSION" "$JBR_URL $JBR_SHA256" "$(android_dir)" "$(android_pin)"
        ;;
    *)
        echo "error: unknown component $1" >&2
        exit 2
        ;;
    esac
}

# manifest_of <directory>: one sorted line per file (its SHA-256) and per link (its target).
manifest_of() {
    (
        cd "$1"
        find . -type f -print0 | xargs -0 -r -n 256 -P "$(nproc)" sha256sum
        find . -type l -printf 'link %p -> %l\n'
    ) | LC_ALL=C sort -k 2
}

# current <directory> <pin>: installed from exactly this pin, with a manifest.
current() {
    [ -f "$1.manifest" ] && [ -f "$1.pin" ] && [ "$(cat "$1.pin")" = "$2" ]
}

# seal <directory> <pin>: record the manifest, then the pin, which marks the entry complete.
seal() {
    manifest_of "$1" >"$1.manifest.tmp"
    mv "$1.manifest.tmp" "$1.manifest"
    echo "$2" >"$1.pin.tmp"
    mv "$1.pin.tmp" "$1.pin"
}

# unpack <directory> <url> <sha256>: replace <directory> with the verified archive's contents.
unpack() {
    local dir="$1" url="$2" sum="$3" archive
    rm -rf "$dir" "$dir.tmp" "$dir.pin" "$dir.manifest"
    mkdir -p "$dir.tmp"
    archive="$dir.tmp/$(basename "${url%%\?*}")"
    echo "installing $(basename "$dir") from $url" >&2
    curl --fail --location --silent --show-error --retry 3 --output "$archive" "$url"
    if ! echo "$sum  $archive" | sha256sum --check --status; then
        sha256sum "$archive" >&2
        rm -rf "$dir.tmp"
        fail "$url does not match its pinned SHA-256 $sum"
    fi
    case "$archive" in
    *.zip) unzip -q "$archive" -d "$dir.tmp" ;;
    *.tar.xz) tar --extract --xz --file "$archive" --directory "$dir.tmp" ;;
    *) tar --extract --gzip --file "$archive" --directory "$dir.tmp" ;;
    esac
    rm -f "$archive"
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
    local bin
    install_swift
    if ! current "$(format_dir)" "$(format_pin)"; then
        unpack "$(format_dir)" "$SWIFT_FORMAT_URL" "$SWIFT_FORMAT_SHA256"
        echo "building swift-format $SWIFT_FORMAT_VERSION" >&2
        (cd "$(format_dir)/swift-format-$SWIFT_FORMAT_VERSION" &&
            PATH="$(swift_bin):$PATH" swift build -c release --product swift-format >&2)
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

install_android() {
    local sdk spec package revision installed
    local names=()
    install_jdk
    archive "$TOOLS/jdk-$JDK17_VERSION" "$JDK17_URL" "$JDK17_SHA256"
    archive "$TOOLS/jbr-$JBR_VERSION" "$JBR_URL" "$JBR_SHA256"
    sdk="$(android_dir)"
    current "$sdk" "$(android_pin)" && return 0
    rm -rf "$sdk" "$sdk.pin" "$sdk.manifest"
    unpack "$sdk/cmdline-tools/download" "$ANDROID_TOOLS_URL" "$ANDROID_TOOLS_SHA256"
    mv "$sdk/cmdline-tools/download/cmdline-tools" "$sdk/cmdline-tools/latest"
    rm -rf "$sdk/cmdline-tools/download"
    for spec in "${ANDROID_PACKAGES[@]}"; do names+=("${spec%=*}"); done
    echo "installing Android SDK packages: ${names[*]}" >&2
    # Installing a package accepts its license, as the hosted runner images do.
    JAVA_HOME="$(jdk_home)" "$sdk/cmdline-tools/latest/bin/sdkmanager" --sdk_root="$sdk" "${names[@]}" >&2
    for spec in "${ANDROID_PACKAGES[@]}"; do
        package="${spec%=*}"
        revision="${spec##*=}"
        installed="$(sed -n 's/^Pkg\.Revision *= *//p' "$sdk/${package//;//}/source.properties" 2>/dev/null)"
        [ "$installed" = "$revision" ] ||
            fail "sdkmanager installed $package revision '${installed:-none}', pinned $revision"
    done
    seal "$sdk" "$(android_pin)"
}

# verify <component>...: the cache is read-only to this user, and every entry matches this
# checkout's pins and its own manifest.
verify() {
    local writable dir pin
    [ -d "$TOOLS" ] || fail "no toolchain cache at $TOOLS"
    writable="$(find "$TOOLS" -writable -print -quit)"
    [ -z "$writable" ] || fail "$(id -un) can write $writable; the CI toolchain cache must be read-only to jobs"
    while IFS=$'\t' read -r dir pin; do
        if ! current "$dir" "$pin"; then
            echo "error: $dir is missing or was installed from other pins than this checkout's." >&2
            echo "The owner installs them with" >&2
            echo "  ssh -t trogdor sudo /bin/bash <checkout>/scripts/ci/register-trogdor-runner.sh" >&2
            exit 1
        fi
        if ! manifest_of "$dir" | cmp --silent - "$dir.manifest"; then
            echo "error: $dir differs from $dir.manifest" >&2
            manifest_of "$dir" | diff "$dir.manifest" - | head -n 20 >&2 || true
            exit 1
        fi
        echo "verified $dir ($(wc -l <"$dir.manifest") entries)" >&2
    done < <(for component in "$@"; do entries "$component"; done | sort -u)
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
    [ "$(uname -s)-$(uname -m)" = "Linux-x86_64" ] ||
        fail "these pins are for Linux x86_64; on macOS use the tools CONTRIBUTING.md names"
    if [ "$mode" = github ]; then
        : "${GITHUB_PATH:?not running under GitHub Actions}"
        verify "$@"
    elif [ "$mode" != versions ]; then
        mkdir -p "$TOOLS"
    fi
    # A directory added later comes first on PATH, under GitHub Actions and with `shell` alike, so
    # name `static` after `swift`: its swift-format 604.0.0 must shadow the toolchain's own.
    for component in "$@"; do
        entries "$component" >/dev/null
        if [ "$mode" = versions ]; then
            versions "$component"
            continue
        fi
        [ "$mode" = github ] || "install_$component"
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
