import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

fun conestSecret(propertyName: String, envName: String): String? {
    return (providers.gradleProperty(propertyName).orNull ?: System.getenv(envName))
        ?.trim()
        ?.takeIf { it.isNotEmpty() }
}

val conestReleaseStoreFile = conestSecret("conest.android.storeFile", "CONEST_ANDROID_KEYSTORE")
val conestReleaseStorePassword =
    conestSecret("conest.android.storePassword", "CONEST_ANDROID_KEYSTORE_PASSWORD")
val conestReleaseKeyAlias = conestSecret("conest.android.keyAlias", "CONEST_ANDROID_KEY_ALIAS")
val conestReleaseKeyPassword =
    conestSecret("conest.android.keyPassword", "CONEST_ANDROID_KEY_PASSWORD")
val conestReleaseSigningConfigured =
    conestReleaseStoreFile != null &&
        conestReleaseStorePassword != null &&
        conestReleaseKeyAlias != null &&
        conestReleaseKeyPassword != null

val rawCanary = providers.environmentVariable("CONEST_RAW_CANARY").orNull == "true"
val isolatedLab = providers.environmentVariable("CONEST_ISOLATED_LAB").orNull == "true"
val packageDebugTdlib = !isolatedLab &&
    providers.environmentVariable("CONEST_ANDROID_TDLIB").orNull == "true"

val labProfile = providers.environmentVariable("CONEST_ANDROID_LAB_PROFILE").orNull == "true"
check(!rawCanary || (!isolatedLab && !labProfile)) { "Raw canary requires its own Debug sandbox" }
check(!labProfile || packageDebugTdlib) { "Android lab profile requires the standard Debug kit" }

val conestAndroidTargets =
    (System.getenv("CON_ANDROID_TARGETS")
        ?: "arm64-v8a,armeabi-v7a,x86,x86_64")
        .split(',')
        .map { it.trim() }
        .filter { it.isNotEmpty() }

android {
    if (isolatedLab) {
        sourceSets.getByName("debug").manifest.srcFile("src/transportLab/AndroidManifest.xml")
    }
    namespace = "dev.conest.conest"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "dev.conest.conest"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        manifestPlaceholders["conestAppLabel"] = "Conest"
        // Only the ABIs Conest's own native code is built for: other ABIs'
        // plugin libraries (such as ML Kit's barcode reader) only add size.
        ndk {
            abiFilters += conestAndroidTargets
        }
    }

    signingConfigs {
        // Debug builds (the device lab) share one public debug key, so a
        // newer CI build updates the one installed, keeping its data. Never
        // used for releases: the debug package is separate from Conest's.
        getByName("debug") {
            storeFile = file("debug-shared.keystore")
            storePassword = "android"
            keyAlias = "androiddebugkey"
            keyPassword = "android"
        }
        create("release") {
            if (conestReleaseSigningConfigured) {
                storeFile = file(conestReleaseStoreFile!!)
                storePassword = conestReleaseStorePassword
                keyAlias = conestReleaseKeyAlias
                keyPassword = conestReleaseKeyPassword
            }
        }
    }

    buildTypes {
        debug {
            // Debug battle-test builds install alongside stable/nightly and
            // use a separate Android sandbox, identity, cache, and updater
            // state. They can therefore be installed on physical devices
            // without overwriting a user's real Conest installation.
            applicationIdSuffix = when {
                rawCanary -> ".debug.raw"
                isolatedLab -> ".debug.transportlab"
                else -> ".debug"
            }
            versionNameSuffix = if (rawCanary) "-raw-canary" else "-debug"
            manifestPlaceholders["conestAppLabel"] = when {
                rawCanary -> "Conest Raw Canary"
                isolatedLab -> "Conest Lab"
                else -> "Conest Debug"
            }
        }
        if (labProfile) {
            // Flutter defines profile before this block runs. Set the sandbox
            // explicitly as the custom debug suffix is assigned above.
            getByName("profile") {
                applicationIdSuffix = ".debug"
                versionNameSuffix = "-debug"
                signingConfig = signingConfigs.getByName("debug")
                isDebuggable = true
                manifestPlaceholders["conestAppLabel"] = "Conest Debug"
            }
        }
        release {
            signingConfig = signingConfigs.getByName("release")
        }
    }

    sourceSets.getByName("main").jniLibs.srcDir(
        layout.buildDirectory.dir("conestNativeJniLibs")
    )
    // Tor's pluggable transport client (tool/build_lyrebird.sh), when built.
    sourceSets.getByName("main").jniLibs.srcDir(
        layout.buildDirectory.dir("lyrebirdJniLibs")
    )
    // Only the standard Debug workflow opts into its freshly staged TDLib.
    if (packageDebugTdlib) {
        sourceSets.getByName("debug").jniLibs.srcDir(layout.buildDirectory.dir("tdlib/jniLibs"))
        sourceSets.getByName("debug").assets.srcDir(layout.buildDirectory.dir("tdlib/assets"))
    }
    if (labProfile) {
        val staged = layout.buildDirectory.dir("tdlib")
        sourceSets.getByName("profile").jniLibs.srcDir(staged.map { it.dir("jniLibs") })
        sourceSets.getByName("profile").assets.srcDir(staged.map { it.dir("assets") })
    }
    // Extract native libraries on install: Android only runs programs from
    // the native library directory, and lyrebird is one.
    packaging {
        jniLibs {
            useLegacyPackaging = true
            // The helper already stripped and hashed the exact library we ship.
            if (packageDebugTdlib) keepDebugSymbols += "**/libtdjson.so"
        }
    }
}

val conestAndroidSdk =
    providers.environmentVariable("ANDROID_SDK_ROOT").orNull
        ?: providers.environmentVariable("ANDROID_HOME").orNull
        ?: run {
            val localPropertiesFile = rootProject.file("local.properties")
            if (!localPropertiesFile.isFile) {
                null
            } else {
                val localProperties = Properties()
                localPropertiesFile.inputStream().use { input ->
                    localProperties.load(input)
                }
                localProperties.getProperty("sdk.dir")
            }
        }
// CI installs Flutter's exact NDK under ANDROID_HOME. A runner may also
// export the path to a different preinstalled NDK. Match build_lyrebird.sh.
val conestCi = providers.environmentVariable("CI").orNull == "true" ||
    providers.environmentVariable("GITHUB_ACTIONS").orNull == "true"
val conestInstalledNdk = listOfNotNull(
    providers.environmentVariable("ANDROID_HOME").orNull,
    conestAndroidSdk,
).firstNotNullOfOrNull { sdk ->
    File(sdk, "ndk/${android.ndkVersion}").takeIf { sdk.isNotBlank() && it.isDirectory }?.absolutePath
}
val conestExplicitNdk =
    providers.environmentVariable("ANDROID_NDK_HOME").orNull?.takeIf { it.isNotBlank() }
        ?: providers.environmentVariable("ANDROID_NDK_ROOT").orNull?.takeIf { it.isNotBlank() }
val conestAndroidNdkHome = if (conestCi) {
    conestInstalledNdk ?: conestExplicitNdk
} else {
    conestExplicitNdk ?: conestInstalledNdk
}

val buildConestNative by tasks.registering(Exec::class) {
    val repositoryRoot = rootProject.projectDir.parentFile
    val outputDirectory = layout.buildDirectory.dir("conestNativeJniLibs")
    workingDir(repositoryRoot)
    if (conestAndroidNdkHome != null) {
        // opusic-sys needs the NDK root for its bundled CMake build. cargo-ndk
        // can locate the NDK independently but does not expose this variable
        // to dependency build scripts on every supported version.
        environment("ANDROID_NDK_HOME", conestAndroidNdkHome)
        environment("ANDROID_NDK_ROOT", conestAndroidNdkHome)
    }
    commandLine(
        buildList {
            add("cargo")
            add("ndk")
            for (target in conestAndroidTargets) {
                add("-t")
                add(target)
            }
            add("-o")
            add(outputDirectory.get().asFile.absolutePath)
            add("build")
            add("--locked")
            add("--manifest-path")
            add(File(repositoryRoot, "native/conest_native/Cargo.toml").absolutePath)
            add("--release")
        }
    )
    // A core-only change must invalidate the JNI task before Gradle packages
    // its last output. Cargo handles incremental compilation inside the task.
    inputs.property("androidTargets", conestAndroidTargets)
    inputs.property("androidNdk", conestAndroidNdkHome ?: android.ndkVersion.orEmpty())
    inputs.property("nativeBuildId", providers.environmentVariable("CONEST_BUILD_ID").orElse(""))
    inputs.files(
        File(repositoryRoot, "Cargo.toml"),
        File(repositoryRoot, "Cargo.lock"),
        fileTree(File(repositoryRoot, "native/conest_core/src")),
        File(repositoryRoot, "native/conest_core/Cargo.toml"),
        fileTree(File(repositoryRoot, "native/conest_native/src")),
        File(repositoryRoot, "native/conest_native/Cargo.toml"),
    )
    outputs.dir(outputDirectory)
}

tasks.named("preBuild").configure {
    dependsOn(buildConestNative)
}

flutter {
    source = "../.."
}

gradle.taskGraph.whenReady {
    val releaseTaskRequested = allTasks.any { task ->
        task.path.startsWith(":app:") &&
            (task.name.startsWith("assembleRelease") ||
                task.name.startsWith("bundleRelease") ||
                task.name.startsWith("packageRelease") ||
                task.name.startsWith("validateSigningRelease"))
    }
    if (releaseTaskRequested && !conestReleaseSigningConfigured) {
        throw GradleException(
            "Conest release signing is not configured. Set Gradle properties " +
                "conest.android.storeFile, conest.android.storePassword, " +
                "conest.android.keyAlias, conest.android.keyPassword or the " +
                "CONEST_ANDROID_KEYSTORE, CONEST_ANDROID_KEYSTORE_PASSWORD, " +
                "CONEST_ANDROID_KEY_ALIAS, CONEST_ANDROID_KEY_PASSWORD environment variables."
        )
    }
}

dependencies {
    // USB serial drivers (CDC-ACM, CP210x, CH34x, FTDI) for radios such as
    // RNodes on Android. MIT licensed; pinned.
    implementation("com.github.mik3y:usb-serial-for-android:3.11.0")
}
