pluginManagement {
    val flutterSdkPath =
        run {
            val properties = java.util.Properties()
            file("local.properties").inputStream().use { properties.load(it) }
            val flutterSdkPath = properties.getProperty("flutter.sdk")
            require(flutterSdkPath != null) { "flutter.sdk not set in local.properties" }
            flutterSdkPath
        }

    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")

    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "9.3.1" apply false
    // START: FlutterFire Configuration
    id("com.google.gms.google-services") version("4.4.4") apply false
    // END: FlutterFire Configuration
    id("org.jetbrains.kotlin.android") version "2.4.20" apply false
}

// Polyfill jcenter() removed in Gradle 9 so legacy plugins (e.g. zego_zim) still evaluate cleanly
groovy.lang.GroovyShell(
    org.gradle.api.internal.artifacts.dsl.DefaultRepositoryHandler::class.java.classLoader
).evaluate("""
    org.gradle.api.internal.artifacts.dsl.DefaultRepositoryHandler.metaClass.jcenter = { groovy.lang.Closure c = null ->
        delegate.mavenCentral()
    }
""".trimIndent())

include(":app")
