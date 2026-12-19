// The ClipBridge core: plain Kotlin on the Java standard library only (no Android, no other libraries).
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

val runtime = sourceSets["main"].runtimeClasspath

// Every entry of clipbridge/vectors/v1.json, then pairing and syncing between engines in one process.
tasks.register<JavaExec>("selftest") {
    group = "verification"
    description = "Reproduces the shared test vectors and runs the in-process pairing and sync tests."
    classpath = runtime
    mainClass.set("com.macsboost.clipbridge.core.Cli")
    args("selftest", rootProject.file("../vectors/v1.json").path)
}

// This core against the reference implementation (clipbridge/linux, Python) over the loopback network.
tasks.register<Exec>("interop") {
    group = "verification"
    description = "Runs this core against the Python reference: beacons, sessions, copies, code and key pairing."
    dependsOn("classes")
    val cp = runtime
    val script = rootProject.file("interop/interop.py").path
    doFirst {
        commandLine("python3", script, cp.asPath)
    }
}
