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
    compileSdk = 36        // Android 16

    defaultConfig {
        applicationId = "com.macsboost.boostbar"
        minSdk = 29            // Android 10
        targetSdk = 36         // Android 16, as Google Play asks of new apps and updates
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

    // Release signing: the key comes from the build machine, never from the repository. CI writes it from the
    // ANDROID_KEYSTORE_BASE64 and ANDROID_KEYSTORE_PASSWORD secrets (alias "boostbar"); without them a release build
    // is left unsigned and the release job attaches nothing. Every release must use the same key, or phones refuse
    // the update.
    val keystore = System.getenv("BOOSTBAR_KEYSTORE")?.let { file(it) }?.takeIf { it.exists() }
    signingConfigs {
        if (keystore != null) create("release") {
            storeFile = keystore
            storePassword = System.getenv("BOOSTBAR_KEYSTORE_PASSWORD")
            keyAlias = System.getenv("BOOSTBAR_KEY_ALIAS") ?: "boostbar"
            keyPassword = System.getenv("BOOSTBAR_KEYSTORE_PASSWORD")
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            if (keystore != null) signingConfig = signingConfigs.getByName("release")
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
