// BoostBar for Android. MIT License (see the LICENSE file at the top).
// Two modules: lights (the pattern engine, the layout, the motion and every shape drawn, as plain Kotlin with no
// Android in it, so it is tested and pictured on the build machine) and app (the Android shell around it).
plugins {
    id("com.android.application") version "8.12.0" apply false
    id("com.android.library") version "8.12.0" apply false
    id("org.jetbrains.kotlin.android") version "2.0.21" apply false
    id("org.jetbrains.kotlin.jvm") version "2.0.21" apply false
}
