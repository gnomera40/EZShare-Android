plugins {
    id("com.android.application") version "8.7.0"
}

dependencies {
    implementation("com.google.zxing:core:3.5.3")
}

val cargoManifest = providers.fileContents(layout.projectDirectory.file("../Cargo.toml")).asText
val appVersion = Regex("""(?m)^version\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"\s*$""")
    .find(cargoManifest.get())?.groupValues?.get(1)
    ?: error("Set a numeric release version in android-native/Cargo.toml")
val (major, minor, patch) = appVersion.split('.').map { it.toInt() }
require(major <= 2099 && minor < 1000 && patch < 1000) { "Android version components are out of range" }

android {
    namespace = "com.gnomera.ezshare.nativeapp"
    compileSdk = 35
    ndkVersion = "30.0.16248370"

    defaultConfig {
        applicationId = "com.gnomera.ezshare.rustpreview"
        minSdk = 24
        targetSdk = 35
        versionCode = major * 1_000_000 + minor * 1_000 + patch + 1
        versionName = appVersion
    }

    sourceSets.named("debug") {
        jniLibs.srcDir("../build/rust-libs/debug")
    }
    sourceSets.named("release") {
        jniLibs.srcDir("../build/rust-libs/release")
    }
}
