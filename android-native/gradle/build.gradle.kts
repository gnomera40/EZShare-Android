plugins {
    id("com.android.application") version "8.7.0"
}

android {
    namespace = "com.gnomera.ezshare.nativeapp"
    compileSdk = 35
    ndkVersion = "30.0.16248370"

    defaultConfig {
        applicationId = "com.gnomera.ezshare.rustpreview"
        minSdk = 24
        targetSdk = 35
        versionCode = 1
        versionName = "0.1.0"
    }

    sourceSets.named("main") {
        jniLibs.srcDir("../build/rust-libs")
    }
}
