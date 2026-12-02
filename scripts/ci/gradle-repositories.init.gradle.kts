// CI-only Gradle init script (the android job in .github/workflows/linux-gates.yml installs it into
// ~/.gradle/init.d/). It puts two repositories ahead of the ones each settings.gradle.kts declares:
// Google's Maven repository, and Google's mirror of Maven Central
// (https://maven-central.storage-download.googleapis.com/maven2/, an official Central mirror).
//
// Why: Maven Central's CDN answers some GitHub-hosted runners with HTTP 429 (rate limited) for
// every request for minutes at a time. Gradle then stops asking that repository for the rest of
// the build and reports every later artifact as "Could not find" or "plugin was not found", which
// reads like a typo but is not. The Gradle Plugin Portal answers Central-hosted artifacts with a
// 303 redirect to Central, so it fails the same way. Asking Google's mirror first means Central is
// consulted only for something neither Google repository has. The settings files' own
// repositories stay in place after these, unchanged, and local builds do not use this script.
val centralMirror = "https://maven-central.storage-download.googleapis.com/maven2/"

beforeSettings {
    pluginManagement.repositories {
        google()
        maven(centralMirror) { name = "MavenCentralGoogleMirror" }
    }
    dependencyResolutionManagement.repositories {
        google()
        maven(centralMirror) { name = "MavenCentralGoogleMirror" }
    }
}
