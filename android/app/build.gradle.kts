// The BoostBar Android app: the shell around :lights.
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

// android/VERSION, as major.minor.patch
val appVersion = rootProject.file("VERSION").readText().trim()
val parts = appVersion.split(".").map { it.toInt() }

android {
    namespace = "com.macsboost.boostbar"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.macsboost.boostbar"
        minSdk = 29            // Android 10
        targetSdk = 35
        versionCode = parts[0] * 10000 + parts[1] * 100 + parts[2]
        versionName = appVersion
    }

    buildFeatures {
        buildConfig = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets {
        getByName("main") {
            // ClipBridge's shared test vectors go into the app as they are, for its self-test on the phone.
            assets.srcDir(rootProject.file("../clipbridge/vectors"))
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
        }
    }

    lint {
        abortOnError = false
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

dependencies {
    implementation(project(":lights"))
    implementation(project(":core"))        // ClipBridge's core, unchanged, from clipbridge/android/core
}
