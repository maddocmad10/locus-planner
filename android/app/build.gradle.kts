import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Local signing uses android/key.properties or LOCUS_* variables. Tagged CI
// builds a separate unsigned bundle for a dedicated JDK signing step.
val keystoreProperties = Properties().apply {
    val file = rootProject.file("key.properties")
    if (file.exists()) file.inputStream().use { load(it) }
}

fun signingSetting(property: String, environment: String): String? =
    (keystoreProperties.getProperty(property) ?: System.getenv(environment))
        ?.takeIf { it.isNotBlank() }

val releaseStoreFile = signingSetting("storeFile", "LOCUS_KEYSTORE_FILE")
val releaseStorePassword = signingSetting("storePassword", "LOCUS_KEYSTORE_PASSWORD")
val releaseKeyAlias = signingSetting("keyAlias", "LOCUS_KEY_ALIAS")
val releaseKeyPassword = signingSetting("keyPassword", "LOCUS_KEY_PASSWORD")
val hasReleaseSigning = listOf(
    releaseStoreFile,
    releaseStorePassword,
    releaseKeyAlias,
    releaseKeyPassword,
).all { it != null }

// A release task must never silently fall back to the Android debug key.
// Local/CI build checks that intentionally use the debug key must opt in:
//   flutter build apk --release --android-project-arg=locus.allowDebugSigned=true
// or set ORG_GRADLE_PROJECT_locus.allowDebugSigned=true.
val isReleaseTask = gradle.startParameter.taskNames.any {
    it.contains("Release", ignoreCase = true)
}
val allowDebugSigned =
    (project.findProperty("locus.allowDebugSigned") as String?)?.toBoolean()
        ?: (System.getenv("LOCUS_ALLOW_DEBUG_SIGNING") == "true")
val requireReleaseSigning = providers.gradleProperty("locus_requireReleaseSigning").orNull == "true" ||
    System.getenv("LOCUS_REQUIRE_RELEASE_SIGNING") == "true"
val unsignedBundle = System.getenv("LOCUS_CI_UNSIGNED_BUNDLE") == "true" &&
    !requireReleaseSigning && gradle.startParameter.taskNames.all {
        it.substringAfterLast(':').equals("bundleRelease", ignoreCase = true)
    }
if (isReleaseTask && !unsignedBundle && !hasReleaseSigning && (requireReleaseSigning || !allowDebugSigned)) {
    throw GradleException(
        "Release signing is not configured. Add android/key.properties or the " +
            "LOCUS_KEYSTORE_FILE/LOCUS_KEYSTORE_PASSWORD/LOCUS_KEY_ALIAS/" +
            "LOCUS_KEY_PASSWORD environment variables. For a throwaway build, " +
            "pass -Plocus.allowDebugSigned=true. See docs/ANDROID_RELEASE.md."
    )
}

android {
    namespace = "com.locusplanner.app"
    compileSdk = 36
    ndkVersion = flutter.ndkVersion
    testOptions.unitTests.isIncludeAndroidResources = true

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets {
        getByName("main") {
            // Bundled SQLite3MultipleCiphers libraries. They are loaded by
            // name from `Sqlite3mcLoader` only when live encryption is on.
            jniLibs.srcDir(rootProject.file("../third_party/sqlite3mc/android"))
        }
    }

    defaultConfig {
        // The installed app's identity. Changing it later makes Android treat
        // the app as a different one (no in-place update, separate data), so
        // set it to an ID you own before the first real install. The namespace
        // above and this ID are intentionally the same so the manifest,
        // Kotlin package and plugin registration all agree.
        applicationId = "com.locusplanner.app"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                storeFile = file(releaseStoreFile!!)
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (unsignedBundle) {
                null
            } else if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
            // Shrink the 89 MB universal APK and remove unused resources. The
            // release checklist requires testing reminders, boot re-arm, the
            // widget, QR scan, sync and encryption on a minified build.
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }
}

// Resolve the instrumented SDK through Gradle so CI can cache it. Robolectric's
// own Maven downloader otherwise runs inside JUnit, outside Gradle's cache.
val robolectricSdk by configurations.creating {
    isCanBeConsumed = false
    isTransitive = false
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.5")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.robolectric:robolectric:4.15.1")
    // Match PlatformRemediationTest's @Config(sdk = [34]) and Robolectric 4.15.1.
    robolectricSdk("org.robolectric:android-all-instrumented:14-robolectric-10818077-i7")
}

val stageRobolectricSdk by tasks.registering(Sync::class) {
    from(robolectricSdk)
    into(layout.buildDirectory.dir("robolectric-sdk"))
}

tasks.withType<Test>().configureEach {
    inputs.files(stageRobolectricSdk).withPathSensitivity(PathSensitivity.RELATIVE)
    systemProperty("robolectric.offline", "true")
    systemProperty("robolectric.dependency.dir", layout.buildDirectory.dir("robolectric-sdk").get().asFile.absolutePath)
    testLogging.exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL
}

// AGP packages merged assets for Robolectric. Flutter's copy task also writes
// there, so declare the dependency that Gradle's task validation requires.
tasks.matching { it.name == "packageDebugUnitTestForUnitTest" }.configureEach {
    dependsOn("copyFlutterAssetsDebug")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
