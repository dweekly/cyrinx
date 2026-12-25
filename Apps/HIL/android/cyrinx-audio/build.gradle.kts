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

// The JNI library with the C core, for the computer that runs the unit tests. Without it nothing between
// the Kotlin code and the C code would be tested before a phone runs it. Needs a C compiler, and cmake from
// the Android SDK or the PATH. cyrinx-messaging and the chat app use it too.
val hostNative = tasks.register<Exec>("hostNative") {
    val source = file("src/main/cpp")
    val build = layout.buildDirectory.dir("host-native").get().asFile
    val sdk = androidComponents.sdkComponents.sdkDirectory.get().asFile
    inputs.dir(source)
    inputs.dir(file("../../../../Sources/CCyrinx"))
    outputs.dir(build.resolve("lib"))
    environment("PATH", "$sdk/cmake/4.1.2/bin:${System.getenv("PATH")}")
    commandLine(
        // From nothing each time (seconds): cmake would keep an object newer than a source put back from git.
        "sh", "-c", "rm -rf \"\$2\" && cmake -S \"\$1\" -B \"\$2\" -DCMAKE_LIBRARY_OUTPUT_DIRECTORY=\"\$2/lib\"" +
            " -DCYRINX_JAVA_HOME=\"\$3\" && cmake --build \"\$2\" --parallel",
        "sh", source, build, System.getProperty("java.home"),
    )
}

tasks.withType<Test>().configureEach {
    val library = layout.buildDirectory.dir("host-native/lib")
    dependsOn(hostNative)
    inputs.dir(library) // a change to the C code must rerun the tests
    // The JVM's own check of every JNI call: a wrong one ends the run instead of passing by luck.
    jvmArgs("-Djava.library.path=${library.get().asFile}", "-Xcheck:jni")
}
