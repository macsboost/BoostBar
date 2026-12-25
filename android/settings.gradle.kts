// BoostBar for Android. MIT License (see the LICENSE file at the top).
pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}
rootProject.name = "boostbar-android"
include(":lights", ":app", ":core", ":shell")
// ClipBridge's core and its Android shell are compiled from where they live (PolyForm Noncommercial; see clipbridge/NOTICE.md)
project(":core").projectDir = file("../clipbridge/android/core")
project(":shell").projectDir = file("../clipbridge/android/shell")
