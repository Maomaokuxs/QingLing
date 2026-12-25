plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// 取消手动构建号：versionCode 由版本号自动推导。
// 公式：主版本×1000000 + 次版本×10000 + 修订版×100。
val versionParts = flutter.versionName.split(".").map {
    it.toIntOrNull() ?: error("版本号格式应为 主.次.修订：${flutter.versionName}")
}
require(versionParts.size == 3) { "版本号格式应为 主.次.修订：${flutter.versionName}" }
val derivedVersionCode =
    versionParts[0] * 1_000_000 + versionParts[1] * 10_000 + versionParts[2] * 100

android {
    namespace = "com.qingling.app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.qingling.app"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = derivedVersionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("debug")
            isMinifyEnabled = true
            isShrinkResources = true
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
