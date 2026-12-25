#!/usr/bin/env python3
"""Use the last commit of this repository as somebody else's project does, from an empty folder. Silent.

    scripts/release/outside_projects.py swift 3.0.0      a Mac: Mac and iPhone; Linux: what builds there
    scripts/release/outside_projects.py android 3.0.0    needs the Android SDK that the app guide names

The programs are the ones that the README and docs/ADD_TO_YOUR_APP.md print, so this also fails when their
code no longer compiles. The version's tag is made in a throwaway copy: nothing is tagged or published.
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
MAC = sys.platform == "darwin"
ABIS = ("arm64-v8a", "armeabi-v7a", "x86", "x86_64")


def run(*command, folder, **settings):
    print("+", *command, flush=True)
    return subprocess.run([str(word) for word in command], cwd=folder, check=True, **settings)


def printed(document, language, start):
    """The code block of a document that begins with `start`."""
    blocks = (ROOT / document).read_text().split(f"```{language}\n")[1:]
    found = [block.split("```")[0] for block in blocks if block.startswith(start)]
    if len(found) != 1:
        sys.exit(f"{document}: {len(found)} blocks of {language} begin with {start!r}, not 1")
    return found[0]


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


def copy_of_the_repository(work, version):
    copy = work / "cyrinx"
    run("git", "clone", "--quiet", ROOT, copy, folder=work)
    run("git", "-c", "tag.gpgSign=false", "tag", "--force", f"v{version}", folder=copy)
    return copy


def manifest(copy, version, targets, platforms=".macOS(.v13)"):
    return f"""// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Outside",
    platforms: [{platforms}],
    products: [.library(name: "Phone", targets: ["Phone"])],
    dependencies: [.package(url: "{copy.as_uri()}", exact: "{version}")],
    targets: [
{targets}
    ]
)
"""


def target(kind, name, *products):
    uses = ", ".join(f'.product(name: "{product}", package: "cyrinx")' for product in products)
    return f'        .{kind}(name: "{name}", dependencies: [{uses}]),\n'


def swift(work, version):
    copy = copy_of_the_repository(work, version)
    app = work / "app"
    programs = {"Swap": ("CyrinxMessaging",), "CProgram": ("CCyrinx",), "Guide": ("CyrinxMessaging",)}
    write(app / "Sources/Swap/main.swift", (ROOT / "Examples/AddToYourApp/main.swift").read_text())
    write(app / "Sources/Guide/main.swift",
          printed("docs/ADD_TO_YOUR_APP.md", "swift", "import CyrinxMessaging\n")
          + printed("docs/ADD_TO_YOUR_APP.md", "swift", "let messenger = SoundMessenger()"))
    write(app / "Sources/CProgram/main.c", f"""#include <cyrinx/cyrinx.h>
#include <cyrinx/cyrinx_link.h>
#include <stdio.h>
#include <string.h>

int main(void) {{
    cyrinx_link_config_t config;
    cyrinx_link_config_init(&config);
    config.tx_profile_id = 14;
    config.rx_profile_id = 12;
    config.random_seed = 1;
    cyrinx_link_t *link = NULL;
    const int status = cyrinx_link_create(&config, &link);
    printf("C: version %s, live link status %d\\n", cyrinx_version(), status);
    cyrinx_link_destroy(link);
    return status != 0 || strcmp(cyrinx_version(), "{version}") != 0;
}}
""")
    write(app / "Sources/Phone/Phone.swift", "@_exported import CyrinxMessaging\n"
          + ("@_exported import Cyrinx\n" if MAC else ""))
    phone = ("Cyrinx", "CyrinxMessaging") if MAC else ("CyrinxMessaging",)
    if MAC:
        programs["Codec"] = ("Cyrinx",)
        write(app / "Sources/Codec/main.swift", printed("README.md", "swift", "import Cyrinx\n")
              + 'precondition(decoded.payload == payload)\nprint("Codec: a frame survives the round trip")\n')
        # What was written for 2.0 must still build: its own example programs.
        for name in ("Loopback", "Multiplex", "LargePayload", "AdaptiveBulk"):
            old = run("git", "show", f"v2.0.0:Examples/{name}/main.swift", folder=ROOT, capture_output=True,
                      text=True).stdout
            write(app / f"Sources/Old{name}/main.swift", old)
            programs[f"Old{name}"] = ("Cyrinx",)
    write(app / "Package.swift", manifest(
        copy, version, target("target", "Phone", *phone)
        + "".join(target("executableTarget", name, *uses) for name, uses in programs.items()),
        ".macOS(.v13), .iOS(.v17)"))
    run("swift", "build", "-c", "release", folder=app)
    for name in ("CProgram", "Swap", *(("Codec",) if MAC else ())):
        run("swift", "run", "-c", "release", "--skip-build", name, folder=app, timeout=300)
    if MAC:
        run("xcodebuild", "-quiet", "-scheme", "Phone", "-destination", "generic/platform=iOS",
            "-derivedDataPath", work / "derived", "CODE_SIGNING_ALLOWED=NO", "build", folder=app)
        print("An outside iPhone target builds against Cyrinx and CyrinxMessaging.")


def android(work, version):
    copy = copy_of_the_repository(work, version)
    app = work / "app"
    (app / "third_party").mkdir(parents=True)
    shutil.move(copy, app / "third_party/cyrinx")
    ours = app / "third_party/cyrinx/Apps/HIL/android"
    for name in ("gradlew", "gradle"):
        (shutil.copytree if (ours / name).is_dir() else shutil.copy)(ours / name, app / name)
    # The guide shows three files in one block, each after a comment with its name.
    parts = printed("docs/ADD_TO_YOUR_APP.md", "kotlin", "// settings.gradle.kts\n").split("\n// ")
    settings, top, own = (part.partition("\n")[2] for part in parts)
    write(app / "settings.gradle.kts", """pluginManagement { repositories { google(); mavenCentral() } }
dependencyResolutionManagement { repositories { google(); mavenCentral() } }
rootProject.name = "outside"
include(":app")
""" + settings)
    write(app / "build.gradle.kts", top.replace(
        "plugins {\n", 'plugins {\n    id("com.android.application") version "9.2.1" apply false\n'))
    write(app / "gradle.properties", "android.useAndroidX=true\norg.gradle.jvmargs=-Xmx2g\n")
    write(app / "app/build.gradle.kts", """plugins { id("com.android.application") }
android {
    namespace = "com.example.outside"
    compileSdk = 37
    defaultConfig {
        applicationId = "com.example.outside"
        minSdk = 28
        targetSdk = 37
    }
    buildTypes {
        release {
            isMinifyEnabled = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"))
        }
    }
}
""" + own)
    write(app / "app/src/main/AndroidManifest.xml", """<manifest
    xmlns:android="http://schemas.android.com/apk/res/android">
    <application android:label="Outside">
        <activity android:name=".SwapActivity" android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>
    </application>
</manifest>
""")
    code = app / "app/src/main/kotlin/com/example/outside"
    for name, start in (("Swap", "import com.dweekly.cyrinx.messaging"), ("Screen", "import android.Manifest")):
        write(code / f"{name}.kt",
              "package com.example.outside\n\n" + printed("docs/ADD_TO_YOUR_APP.md", "kotlin", start))
    run("./gradlew", "--no-daemon", ":app:assembleDebug", ":app:assembleRelease",
        ":cyrinx-messaging:testDebugUnitTest", folder=app)
    apk = app / "app/build/outputs/apk/release/app-release-unsigned.apk"
    inside = zipfile.ZipFile(apk).namelist()
    missing = [abi for abi in ABIS if f"lib/{abi}/libcyrinx_audio.so" not in inside]
    if missing:
        sys.exit(f"{apk.name}: no C library for {', '.join(missing)}")
    # Phones with 16 KB memory pages load a library only if it lies on such a boundary.
    sdk = Path(os.environ.get("ANDROID_HOME") or os.environ["ANDROID_SDK_ROOT"])
    zipalign = sorted(sdk.glob("build-tools/*/zipalign"))[-1]
    run(zipalign, "-c", "-P", "16", "4", apk, folder=app)
    print(f"An outside Android app builds, {apk.stat().st_size / 1e6:.1f} MB with all four processor types.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("platform", choices=("swift", "android"))
    parser.add_argument("version")
    options = parser.parse_args()
    with tempfile.TemporaryDirectory() as folder:
        {"swift": swift, "android": android}[options.platform](Path(folder).resolve(), options.version)


if __name__ == "__main__":
    main()
