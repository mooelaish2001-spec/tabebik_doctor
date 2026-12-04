import com.android.build.api.dsl.ApplicationExtension
import com.flutter.gradle.FlutterExtension
import org.gradle.api.JavaVersion
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("com.android.application")
    // AGP 9 provides built-in Kotlin support; do not apply kotlin-android.
    id("dev.flutter.flutter-gradle-plugin")
}

val flutterExtension = extensions.getByType<FlutterExtension>()

extensions.configure<ApplicationExtension>("android") {
    namespace = "com.tabebik.tabebik_doctor"
    compileSdk = flutterExtension.compileSdkVersion
    ndkVersion = flutterExtension.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.tabebik.tabebik_doctor"
        // Android Credential Manager passkeys require Android 9 (API 28) or higher.
        minSdk = maxOf(flutterExtension.minSdkVersion, 28)
        targetSdk = flutterExtension.targetSdkVersion
        versionCode = flutterExtension.versionCode
        versionName = flutterExtension.versionName
    }

    signingConfigs {
        create("release") {
            if (System.getenv("CI") == "true") {
                storeFile = file(
                    requireNotNull(System.getenv("CM_KEYSTORE_PATH")) {
                        "CM_KEYSTORE_PATH is missing. Check Codemagic android_signing configuration."
                    }
                )
                storePassword = requireNotNull(System.getenv("CM_KEYSTORE_PASSWORD")) {
                    "CM_KEYSTORE_PASSWORD is missing from Codemagic."
                }
                keyAlias = requireNotNull(System.getenv("CM_KEY_ALIAS")) {
                    "CM_KEY_ALIAS is missing from Codemagic."
                }
                keyPassword = requireNotNull(System.getenv("CM_KEY_PASSWORD")) {
                    "CM_KEY_PASSWORD is missing from Codemagic."
                }
            }
        }
    }

    buildTypes {
        getByName("release") {
            signingConfig = if (System.getenv("CI") == "true") {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

// Apply Google Services only when the Firebase config file is present.
if (file("google-services.json").exists()) {
    apply(plugin = "com.google.gms.google-services")
}
