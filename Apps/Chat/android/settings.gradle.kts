pluginManagement {
    repositories {
        gradlePluginPortal()
        mavenCentral()
        google()
    }
}
plugins {
    id("org.gradle.toolchains.foojay-resolver-convention") version "1.0.0"
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        mavenCentral()
        google()
    }
}

rootProject.name = "CyrinxChatAndroid"
include(":chatkit")
include(":consumer-compile-check")
include(":app")

// The live transport (C3-31 pre-packaging integration): the C live link through JNI, built from
// the HIL app's cyrinx-audio module in place (no copy, no packaged SDK yet). Apps/Chat/LIVE.md.
include(":cyrinx-audio")
project(":cyrinx-audio").projectDir = file("../../HIL/android/cyrinx-audio")
