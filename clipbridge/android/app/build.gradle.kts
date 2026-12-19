// The ClipBridge Android app: the shell around :core.
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

// clipbridge/android/VERSION, as major.minor.patch
val appVersion = rootProject.file("VERSION").readText().trim()
val parts = appVersion.split(".").map { it.toInt() }

android {
    namespace = "com.macsboost.clipbridge"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.macsboost.clipbridge"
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
            // The shared test vectors go into the app as they are, for the self-test on the phone.
            assets.srcDir(rootProject.file("../vectors"))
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
    implementation(project(":core"))
}
