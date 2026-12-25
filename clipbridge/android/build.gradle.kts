// ClipBridge for Android. PolyForm Noncommercial License 1.0.0; see NOTICE.md.
// Three modules: core (the protocol, plain Kotlin with no Android in it, so it is tested on the build machine against
// the reference), shell (its Android side, which BoostBar compiles too) and app (the standalone ClipBridge app).
plugins {
    id("com.android.application") version "8.12.0" apply false
    id("com.android.library") version "8.12.0" apply false
    id("org.jetbrains.kotlin.android") version "2.0.21" apply false
    id("org.jetbrains.kotlin.jvm") version "2.0.21" apply false
}
