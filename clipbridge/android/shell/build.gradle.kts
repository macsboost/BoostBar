// ClipBridge's Android shell: the service, the page, pairing, Bluetooth, files and the clipboard, around :core.
// Both Android apps compile this: the standalone ClipBridge (clipbridge/android/app) and BoostBar (android/app).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("com.android.library")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.macsboost.clipbridge.shell"
    compileSdk = 36

    defaultConfig {
        minSdk = 29            // Android 10
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets {
        getByName("main") {
            // The shared test vectors go into the app as they are, for the self-test on the phone.
            assets.srcDir(file("../../vectors"))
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
    api(project(":core"))
}
