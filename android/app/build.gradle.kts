import java.security.KeyStore

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "dev.localfiles.localfiles"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "dev.localfiles.localfiles"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // All files access exists from Android 11.
        minSdk = 30
        // Android 17 (37) adds a local network permission that the app does not
        // ask for yet. Raise this only together with that request.
        targetSdk = 36
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    val keystore = System.getenv("ANDROID_KEYSTORE")
    if (keystore != null) {
        val password = System.getenv("ANDROID_KEYSTORE_PASSWORD").orEmpty()
        val keys = KeyStore.getInstance("PKCS12")
        file(keystore).inputStream().use { keys.load(it, password.toCharArray()) }
        signingConfigs.create("release") {
            storeFile = file(keystore)
            storeType = "PKCS12"
            storePassword = password
            // Windows names the key itself when tool/make_signing_key.ps1 makes it.
            keyAlias = keys.aliases().toList().single()
            keyPassword = password
        }
    }

    buildTypes {
        release {
            // GitHub signs with the permanent key, so that an update installs over
            // the old version. Local builds use this computer's debug key.
            signingConfig =
                signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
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
