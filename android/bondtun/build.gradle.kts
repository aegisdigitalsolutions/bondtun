// Bondtun for Android. CI drops this module into the pinned mqvpn checkout
// (engine/mqvpn/android) next to the engine's SDK modules, so it builds with
// the same Gradle, plugin and library versions as the engine.
plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
    id("org.jetbrains.kotlin.plugin.serialization")
}

val ciRun = (System.getenv("GITHUB_RUN_NUMBER") ?: "1").toInt()

android {
    namespace = "com.faxe.bondtun"
    // Compose 1.13 (BOM 2026.11.01) requires compiling against API 37.1.
    compileSdk {
        version = release(37) {
            minorApiLevel = 1
        }
    }

    defaultConfig {
        // Same id as Bondtun Share. Since the signing key was replaced
        // (Dec 2026), an install signed with the old key must be uninstalled once.
        applicationId = "com.faxe.bondrelay"
        minSdk = 29
        // Stay below 37: from 37 on, line sharing over the hotspot/Wi-Fi needs
        // the ACCESS_LOCAL_NETWORK runtime permission (Android 17 local
        // network protection); below it, INTERNET grants it implicitly.
        targetSdk = 36
        versionCode = 1000 + ciRun
        versionName = "4.0.$ciRun"
        // the engine's native library is built for arm64 only
        ndk {
            abiFilters += listOf("arm64-v8a")
        }
    }

    // The signing key is never in the repo. CI writes it from the
    // ANDROID_KEYSTORE_B64 / ANDROID_KEYSTORE_PASSWORD secrets (set them with
    // tools/android-signing.sh) and passes it in here. Without it the release
    // APK comes out unsigned and Android won't install it.
    val keystore = System.getenv("BONDTUN_KEYSTORE")
    if (!keystore.isNullOrBlank()) {
        signingConfigs {
            create("bondtun") {
                storeFile = file(keystore)
                storeType = "pkcs12"
                storePassword = System.getenv("BONDTUN_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("BONDTUN_KEY_ALIAS") ?: "bondtun"
                keyPassword = System.getenv("BONDTUN_KEYSTORE_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            if (!keystore.isNullOrBlank()) {
                signingConfig = signingConfigs.getByName("bondtun")
            }
        }
    }
    // AGP 9 makes unit tests only for the tested build type (debug unless
    // set). CI builds release only, so the profile tests run on release too.
    testBuildType = "release"

    buildFeatures {
        compose = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    lint {
        checkReleaseBuilds = false
        abortOnError = false
    }

    dependenciesInfo {
        includeInApk = false
        includeInBundle = false
    }
}

dependencies {
    implementation(project(":sdk-core"))
    // test mode hands tried numbers straight to the engine (NativeBridge)
    implementation(project(":sdk-native"))
    implementation(project(":sdk-network"))
    // the line-sharing lender (Go, gomobile), built by CI into libs/
    implementation(files("libs/bondtun-mobile.aar"))

    implementation("androidx.core:core-ktx:1.19.1")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.11.0")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.13.0")

    implementation(platform("androidx.compose:compose-bom:2026.11.01"))
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.activity:activity-compose:1.13.0")

    // profile tests (plain JVM): ./gradlew :bondtun:testReleaseUnitTest
    testImplementation("junit:junit:4.13.2")
}
