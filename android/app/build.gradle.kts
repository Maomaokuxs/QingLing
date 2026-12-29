import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// 正式签名配置只存本机 ~/.config/qingling/signing/key.properties，不进仓库。
val keystoreProperties = Properties()
val keystorePropertiesFile = File(
    System.getProperty("user.home"),
    ".config/qingling/signing/key.properties",
)
val releaseSigningAvailable = keystorePropertiesFile.exists()
if (releaseSigningAvailable) {
    FileInputStream(keystorePropertiesFile).use { keystoreProperties.load(it) }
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
    compileSdk = 36
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.qingling.app"
        minSdk = 29 // Android 10，用户定案
        targetSdk = 36
        versionCode = derivedVersionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("release") {
            if (releaseSigningAvailable) {
                storeFile = file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("release")
            isMinifyEnabled = true
            isShrinkResources = true
        }
    }
}

// 正式包缺签名配置时直接失败，绝不回退 debug 签名。
tasks.configureEach {
    if (name.contains("Release") &&
        (name.startsWith("assemble") || name.startsWith("bundle") || name.startsWith("package"))
    ) {
        doFirst {
            check(releaseSigningAvailable) {
                "缺少正式签名配置：${keystorePropertiesFile.absolutePath}"
            }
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

dependencies {
    testImplementation("junit:junit:4.13.2")
}
