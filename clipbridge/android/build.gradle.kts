// ClipBridge for Android. PolyForm Noncommercial License 1.0.0; see NOTICE.md.
// Two modules: core (the protocol, plain Kotlin with no Android in it, so it is tested on the build machine against
// the reference) and app (the Android shell around it).
plugins {
    id("com.android.application") version "8.7.3" apply false
    id("org.jetbrains.kotlin.android") version "2.0.21" apply false
    id("org.jetbrains.kotlin.jvm") version "2.0.21" apply false
}
