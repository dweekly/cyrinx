// CI-only Gradle init script (the android job in .github/workflows/linux-gates.yml installs it into
// ~/.gradle/init.d/). It puts Google's Maven repository and Google's mirror of Maven Central
// (https://maven-central.storage-download.googleapis.com/maven2/, an official Central mirror)
// ahead of the repositories each settings.gradle.kts declares, and, for plugins, the Gradle Plugin
// Portal too, so that Maven Central itself is asked last.
//
// Why: Maven Central's CDN (Cloudflare) answers some GitHub-hosted runners with HTTP 429 (rate
// limited) for every request, for at least the minute or two a job runs. Gradle's failure report
// then calls the artifacts "Could not find" or the plugin "not found" and names no HTTP status (the
// 429 shows only with --info), which reads like a typo but is not. The Gradle Plugin Portal answers
// Central-hosted artifacts with a 303 redirect to Central, so it fails the same way. With Google's
// mirror asked first, Central is consulted only for something none of these repositories has. The
// portal is listed for plugins because some (foojay-resolver-convention) are only there, and a
// settings file that lists Central before the portal (Apps/HIL/android) would otherwise ask Central
// first. The settings files' own repositories stay in place after these, unchanged, and local
// builds do not use this script.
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
