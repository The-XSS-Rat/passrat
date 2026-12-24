plugins {
    id("com.android.application") version "9.5.3" apply false
    id("org.jetbrains.kotlin.jvm") version "2.5.0" apply false
    id("org.jetbrains.kotlin.plugin.compose") version "2.5.0" apply false
}

// Not in this folder: iCloud syncs Documents and makes copies of build files, which break a build.
allprojects { layout.buildDirectory = File(System.getProperty("user.home"), "Library/Caches/PassRat Android build/${project.name}") }
