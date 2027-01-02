// SPDX-License-Identifier: MPL-2.0

import com.android.build.api.artifact.SingleArtifact
import java.io.File

plugins {
    id("com.android.application")
}

fun findOxrsysVersionFile(): File {
    return generateSequence(rootProject.projectDir) { it.parentFile }
        .map { File(it, "config/OXRSysVersion.xcconfig") }
        .firstOrNull { it.isFile }
        ?: rootProject.file("../../config/OXRSysVersion.xcconfig")
}

val oxrsysVersionFile = findOxrsysVersionFile()
require(oxrsysVersionFile.isFile) {
    "OXRSys version config is missing at ${oxrsysVersionFile.path}"
}
val oxrsysVersionConfig = oxrsysVersionFile.readLines()
    .map { it.substringBefore("//").trim() }
    .filter { it.contains("=") }
    .associate {
        val parts = it.split("=", limit = 2)
        parts[0].trim() to parts[1].trim()
    }
val oxrsysVersion = oxrsysVersionConfig["OXRSYS_VERSION"]
    ?: error("OXRSYS_VERSION is missing from ${oxrsysVersionFile.path}")
require(Regex("""\d+\.\d+\.\d+""").matches(oxrsysVersion)) {
    "OXRSYS_VERSION must use MAJOR.MINOR.PATCH in ${oxrsysVersionFile.path}"
}
val oxrsysBuild = oxrsysVersionConfig["OXRSYS_BUILD"]?.toIntOrNull()
    ?: error("OXRSYS_BUILD must be an integer in ${oxrsysVersionFile.path}")

val preferredDisplayRefreshRateHz =
    providers.gradleProperty("oxrsysAndroidDisplayRefreshRateHz").orElse("72")

val releaseSigning = mapOf(
    "STORE_FILE" to providers.environmentVariable("OXRSYS_ANDROID_STORE_FILE").orNull,
    "STORE_PASSWORD" to providers.environmentVariable("OXRSYS_ANDROID_STORE_PASSWORD").orNull,
    "KEY_ALIAS" to providers.environmentVariable("OXRSYS_ANDROID_KEY_ALIAS").orNull,
    "KEY_PASSWORD" to providers.environmentVariable("OXRSYS_ANDROID_KEY_PASSWORD").orNull,
)
val hasAnyReleaseSigning = releaseSigning.values.any { !it.isNullOrEmpty() }
val hasAllReleaseSigning = releaseSigning.values.all { !it.isNullOrEmpty() }
if (hasAnyReleaseSigning && !hasAllReleaseSigning) {
    throw GradleException(
        "Set all four OXRSYS_ANDROID_STORE_FILE, OXRSYS_ANDROID_STORE_PASSWORD, " +
            "OXRSYS_ANDROID_KEY_ALIAS, and OXRSYS_ANDROID_KEY_PASSWORD variables or leave all unset."
    )
}

android {
    namespace = "net.demonixis.oxrsys.android"
    compileSdk = 35

    lint {
        abortOnError = false
    }

    defaultConfig {
        applicationId = "net.demonixis.oxrsys.android"
        minSdk = 29          // Quest 1 minimum
        targetSdk = 32       // Meta recommends targetSdk 32 for Quest
        versionCode = oxrsysBuild
        versionName = oxrsysVersion

        ndk {
            abiFilters += "arm64-v8a"  // Quest/Pico are all arm64
        }

        externalNativeBuild {
            cmake {
                arguments += listOf(
                    "-DANDROID_STL=c++_shared",
                    "-DANDROID_PLATFORM=android-29",
                    "-DOXRSYS_BUILD=$oxrsysBuild",
                    "-DOXRSYS_PREFERRED_DISPLAY_REFRESH_RATE_HZ=${preferredDisplayRefreshRateHz.get()}"
                )
            }
        }
    }

    if (hasAllReleaseSigning) {
        signingConfigs {
            create("release") {
                storeFile = file(releaseSigning.getValue("STORE_FILE")!!)
                storePassword = releaseSigning.getValue("STORE_PASSWORD")
                keyAlias = releaseSigning.getValue("KEY_ALIAS")
                keyPassword = releaseSigning.getValue("KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        debug {
            isDebuggable = true
            externalNativeBuild {
                cmake {
                    arguments += listOf(
                        "-DOXRSYS_ANDROID_BUILD_PROFILE=Debug",
                        "-DOXRSYS_ANDROID_STABLE_RELEASE=OFF"
                    )
                }
            }
        }
        release {
            isMinifyEnabled = false
            isDebuggable = !hasAllReleaseSigning
            signingConfig = if (hasAllReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug") // Use debug key for sideloading
            }
            externalNativeBuild {
                cmake {
                    arguments += listOf(
                        "-DOXRSYS_ANDROID_BUILD_PROFILE=ReleaseStable",
                        "-DOXRSYS_ANDROID_STABLE_RELEASE=ON"
                    )
                }
            }
        }
        create("optimizedRelease") {
            isMinifyEnabled = false
            isDebuggable = false
            signingConfig = signingConfigs.getByName("debug")
            matchingFallbacks += listOf("release")
            externalNativeBuild {
                cmake {
                    arguments += listOf(
                        "-DOXRSYS_ANDROID_BUILD_PROFILE=OptimizedRelease",
                        "-DOXRSYS_ANDROID_STABLE_RELEASE=OFF"
                    )
                }
            }
        }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1+"
        }
    }

    // Quest apps are landscape-only, no need for portrait resources
    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
    }
}

// Keep the normal AGP output and stage one APK for both headset families.
androidComponents.onVariants(androidComponents.selector().withBuildType("release")) { variant ->
    val releaseApks = variant.artifacts.get(SingleArtifact.APK)
    val suffix = if (hasAllReleaseSigning) "" else "-sideload"
    tasks.register<Sync>("stageHeadsetApk") {
        group = "build"
        description = "Stage the stable Quest and PICO APK for distribution."
        from(releaseApks) {
            include("*.apk")
            rename { "OXRSys-quest-pico-$oxrsysVersion-$oxrsysBuild$suffix.apk" }
        }
        duplicatesStrategy = DuplicatesStrategy.FAIL
        into(layout.buildDirectory.dir("outputs/headset"))
    }
}

dependencies {
    // OpenXR loader is built from source via CMake FetchContent.
    // The critical manifest entries (permissions + queries) that the AAR normally
    // provides via manifest merger are added manually in AndroidManifest.xml.
}
