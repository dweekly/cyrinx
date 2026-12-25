import org.jetbrains.kotlin.gradle.dsl.JvmTarget

// Experimental: messages by sound for an app, over cyrinx-audio (docs/MESSAGING.md). Built by CI, not
// published.
plugins {
    id("com.android.library")
}

android {
    namespace = "com.dweekly.cyrinx.messaging"
    compileSdk = 37

    defaultConfig {
        minSdk = 26 // live sound needs 28, which SoundMessenger.start checks
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    // Tests with the real C code run in the unit tests and on a phone.
    sourceSets {
        getByName("test").kotlin.directories += "src/sharedTest/java"
        getByName("androidTest").kotlin.directories += "src/sharedTest/java"
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

kotlin {
    explicitApi()
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

dependencies {
    implementation(project(":cyrinx-audio"))
    api("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.11.0") // events is a Flow

    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.11.0")
    androidTestImplementation("junit:junit:4.13.2")
    androidTestImplementation("androidx.test:runner:1.7.0")
}

tasks.withType<Test>().configureEach {
    // The C code and its JNI layer, built for this computer: cyrinx-audio/build.gradle.kts.
    val library = project(":cyrinx-audio").layout.buildDirectory.dir("host-native/lib")
    dependsOn(":cyrinx-audio:hostNative")
    inputs.dir(library)
    inputs.dir(rootProject.file("../../../Sources/CCyrinx/include")) // LinkCodesTest reads the headers
    jvmArgs("-Djava.library.path=${library.get().asFile}", "-Xcheck:jni")
}
