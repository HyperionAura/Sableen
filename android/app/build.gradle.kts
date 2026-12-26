import java.util.Properties

plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

val signingFile = rootProject.file("key.properties")
val releaseKey = if (signingFile.exists()) Properties().apply {
    signingFile.inputStream().use { load(it) }
} else null

android {
    namespace = "com.blue.sableen"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.blue.sableen"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionName = flutter.versionName
        // A single-platform build still receives media_kit libraries for all
        // ABIs. Only advertise architectures that also have Flutter and Rust.
        if (project.findProperty("split-per-abi") != "true") {
            val target = project.findProperty("target-platform")
            val abi = when (target) {
                "android-arm64" -> "arm64-v8a"
                "android-arm" -> "armeabi-v7a"
                "android-x64" -> "x86_64"
                else -> null
            }
            if (abi != null) {
                ndk.abiFilters.clear()
                ndk.abiFilters.add(abi)
            }
        }
        // Flutter's +build can restart for each release. Android upgrades need
        // an increasing code even when the build number restarts at 1.
        val (major, minor, patch) = flutter.versionName.split('.').map(String::toInt)
        require(major in 0..20 && minor in 0..99 && patch in 0..99 && flutter.versionCode in 1..99)
        versionCode = major * 1_000_000 + minor * 10_000 + patch * 100 + flutter.versionCode
    }

    signingConfigs {
        releaseKey?.let { properties ->
            create("release") {
                fun value(key: String) = requireNotNull(properties.getProperty(key)?.takeIf { it.isNotBlank() }) {
                    "Missing $key in android/key.properties"
                }
                storeFile = rootProject.file(value("storeFile"))
                storePassword = value("storePassword")
                keyAlias = value("keyAlias")
                keyPassword = value("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName(if (releaseKey == null) "debug" else "release")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
