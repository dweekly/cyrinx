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
