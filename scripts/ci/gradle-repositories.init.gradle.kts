// CI-only Gradle init script (the android job in .github/workflows/linux-gates.yml installs it into
// ~/.gradle/init.d/). It puts Google's Maven repository and Google's mirror of Maven Central
// (https://maven-central.storage-download.googleapis.com/maven2/, an official Central mirror)
// ahead of the repositories each settings.gradle.kts declares, and, for plugins, the Gradle Plugin
// Portal too, so that Maven Central itself is asked last.
//
// Why: Maven Central's CDN answers some GitHub-hosted runners with HTTP 429 (rate limited) for
// every request for minutes at a time. Gradle then stops asking that repository for the rest of
// the build and reports every later artifact as "Could not find" or "plugin was not found", which
// reads like a typo but is not. The Gradle Plugin Portal answers Central-hosted artifacts with a
// 303 redirect to Central, so it fails the same way. Asking Google's mirror first means Central is
// consulted only for something none of these repositories has. The portal is listed for plugins
// because some (foojay-resolver-convention) are only there, and a settings file that lists Central
// before the portal (Apps/HIL/android) would otherwise ask Central first and fail. The settings files' own
// repositories stay in place after these, unchanged, and local builds do not use this script.
val centralMirror = "https://maven-central.storage-download.googleapis.com/maven2/"

beforeSettings {
    pluginManagement.repositories {
        google()
        maven(centralMirror) { name = "MavenCentralGoogleMirror" }
        gradlePluginPortal()
    }
    dependencyResolutionManagement.repositories {
        google()
        maven(centralMirror) { name = "MavenCentralGoogleMirror" }
    }
}
