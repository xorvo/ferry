import java.io.File

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
    id("org.jetbrains.kotlin.plugin.serialization")
}

val releaseStoreFilePath = System.getenv("FERRY_KEYSTORE_PATH")
    ?: project.findProperty("FERRY_KEYSTORE_PATH") as String?
val releaseStorePassword = System.getenv("FERRY_KEYSTORE_PASSWORD")
    ?: project.findProperty("FERRY_KEYSTORE_PASSWORD") as String?
val releaseKeyAlias = System.getenv("FERRY_KEY_ALIAS")
    ?: project.findProperty("FERRY_KEY_ALIAS") as String?
    ?: "ferry"
val releaseKeyPassword = System.getenv("FERRY_KEY_PASSWORD")
    ?: project.findProperty("FERRY_KEY_PASSWORD") as String?
    ?: releaseStorePassword

val appVersionCode = (System.getenv("FERRY_VERSION_CODE")
    ?: project.findProperty("FERRY_VERSION_CODE") as String?
    ?: "11").toInt()
val appVersionName = System.getenv("FERRY_VERSION_NAME")
    ?: project.findProperty("FERRY_VERSION_NAME") as String?
    ?: "0.3.1"

android {
    namespace = "com.xorvo.ferry"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.xorvo.ferry"
        minSdk = 26
        targetSdk = 35
        versionCode = appVersionCode
        versionName = appVersionName
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    signingConfigs {
        if (!releaseStoreFilePath.isNullOrBlank() && File(releaseStoreFilePath).exists()) {
            create("release") {
                storeFile = File(releaseStoreFilePath)
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
                enableV1Signing = true
                enableV2Signing = true
                enableV3Signing = true
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
        }
        debug {
            isMinifyEnabled = false
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    packaging {
        resources {
            excludes += setOf(
                "/META-INF/{AL2.0,LGPL2.1}",
                "META-INF/versions/9/OSGI-INF/MANIFEST.MF"
            )
        }
    }
}

dependencies {
    val composeBom = platform("androidx.compose:compose-bom:2024.12.01")
    implementation(composeBom)
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-graphics")
    implementation("androidx.compose.ui:ui-tooling-preview")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")

    // Coroutines & JSON
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.7.3")

    // Networking
    implementation("com.squareup.okhttp3:okhttp:4.12.0")

    // Cryptography (ECDSA P-256 X.509 cert gen, X25519 ECDH, Ed25519, HKDF, AES-GCM)
    implementation("org.bouncycastle:bcprov-jdk18on:1.79")
    implementation("org.bouncycastle:bcpkix-jdk18on:1.79")

    // QR Code generation & offline camera scanner (works with or without Play Services)
    implementation("com.google.zxing:core:3.5.3")
    implementation("com.journeyapps:zxing-android-embedded:4.3.0")

    // Unit testing
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.9.0")
}
