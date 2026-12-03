allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

// The Firebase Android SDK the FlutterFire plugins (third_party/firebase) build
// against, instead of firebase_core's BoM 35: BoM 35's libraries carry Kotlin
// 2.4 metadata, which this project's Kotlin 2.1 can't read, and Kotlin 2.3+
// doesn't build sentry_flutter (language version 1.8).
extra["FlutterFire"] = mapOf("FirebaseSDKVersion" to "34.19.0")

val newBuildDir: Directory = rootProject.layout.buildDirectory.dir("../../build").get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
