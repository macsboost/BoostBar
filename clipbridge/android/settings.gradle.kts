// ClipBridge for Android. PolyForm Noncommercial License 1.0.0; see NOTICE.md.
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
rootProject.name = "clipbridge-android"
include(":core", ":shell", ":app")
