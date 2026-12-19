// The lights: plain Kotlin on the Java standard library only (no Android, no other libraries).
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("org.jetbrains.kotlin.jvm")
}

java {
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

// The build machine's tools (the self-test runner and the picture maker). They are not part of the app.
val tools = sourceSets.create("tools") {
    compileClasspath += sourceSets["main"].output + sourceSets["main"].compileClasspath
    runtimeClasspath += output + sourceSets["main"].runtimeClasspath
}

// The pattern engine against the Mac and Windows numbers, then the layout, the motion, the drawing and the settings.
tasks.register<JavaExec>("selftest") {
    group = "verification"
    description = "Checks the lights against the desktop's pattern numbers, and the layout, motion and settings."
    classpath = tools.runtimeClasspath
    mainClass.set("SnapshotKt")
    jvmArgs("-Djava.awt.headless=true")
    args("selftest")
}

// Pictures of what the phone draws, made on the build machine from the same code.
tasks.register<JavaExec>("snapshot") {
    group = "verification"
    description = "Writes pictures of the lights, the bar and the meters as the phone draws them."
    classpath = tools.runtimeClasspath
    mainClass.set("SnapshotKt")
    jvmArgs("-Djava.awt.headless=true")
    args("snapshot", layout.buildDirectory.dir("snapshots").get().asFile.path)
}
