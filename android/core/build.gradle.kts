plugins { id("org.jetbrains.kotlin.jvm") }

kotlin { compilerOptions { jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17 } }
java { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }

dependencies {
    // Android has its own copy of this one.
    compileOnly("org.json:json:20250517")
    testImplementation("org.json:json:20250517")
    testImplementation("junit:junit:4.13.2")
}

tasks.test {
    // The Mac's own made-up examples.
    systemProperty("examples", rootDir.resolve("../Tests/PassRatCoreTests").path)
    systemProperty("examples.windows", rootDir.resolve("../../passrat-windows/vectors").path)
}
