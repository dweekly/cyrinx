import org.jetbrains.kotlin.gradle.dsl.JvmTarget

// Internal Android library: the canonical C streaming receiver and transmitter, built from
// Sources/CCyrinx with the NDK, behind a small Kotlin API that connects them to AudioRecord and
// AudioTrack. docs/ANDROID_AUDIO.md describes it.
plugins {
    id("com.android.library")
}

android {
    namespace = "com.dweekly.cyrinx.audio"
    compileSdk = 37
    ndkVersion = "27.2.12479018"

    defaultConfig {
        minSdk = 26
        consumerProguardFiles("consumer-rules.pro")
        ndk {
            abiFilters += listOf("arm64-v8a", "armeabi-v7a", "x86_64", "x86")
        }
        externalNativeBuild {
            cmake {
                arguments += listOf("-DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON")
            }
        }
    }

    buildTypes {
        getByName("debug") {
            // Allocation counter for the gate evidence; never in a release build.
            externalNativeBuild {
                cmake {
                    arguments += listOf("-DCYRINX_ALLOC_PROBE=ON")
                }
            }
        }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "4.1.2"
        }
    }

    testOptions {
        // ReceiveOptions and TransmitOptions default to android.os calls; the JVM tests inject
        // their own clock, and stubbed framework calls return defaults instead of throwing.
        unitTests.isReturnDefaultValues = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

dependencies {
    testImplementation("junit:junit:4.13.2")
}
