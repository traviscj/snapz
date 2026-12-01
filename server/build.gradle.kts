import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
  application
  alias(libs.plugins.kotlinJvm)
}

group = "tcj"
version = "1.0-SNAPSHOT"

repositories {
  mavenCentral()
}

application {
  mainClass.set("tcj.snapz.SnapzAppKt")
  // The server only uses java.awt to decode and scale images; without this a Mac shows it as an app (and gives it focus).
  applicationDefaultJvmArgs = listOf("-Djava.awt.headless=true")
}

dependencies {
  implementation(libs.misk)
  implementation(libs.miskActions)
  implementation(libs.miskAdmin)
  implementation(libs.miskConfig)
  implementation(libs.miskClustering)
  implementation(libs.miskCore)
  implementation(libs.miskCron)
  implementation(libs.miskCrowdsec)
  implementation(libs.miskFeedz)
  implementation(libs.miskInject)
  implementation(libs.miskJdbc)
  implementation(libs.miskOidc)
  implementation(libs.miskPrometheus)
  implementation(libs.miskRateLimitMysql)
  implementation(libs.miskService)
  implementation(libs.mysql)
  implementation(libs.slf4jSimple)
  implementation(libs.zxingCore)
  implementation(libs.zxingJavase)

  testImplementation(libs.miskTesting)
  testImplementation(testFixtures(libs.miskCrowdsec))
  testImplementation(testFixtures(libs.miskOidc))
  testImplementation(platform(libs.junitBom))
  testImplementation(libs.junitApi)
  testRuntimeOnly(libs.junitEngine)
  testRuntimeOnly(libs.junitPlatformLauncher)
  testImplementation(libs.assertj)
}

java {
  sourceCompatibility = JavaVersion.VERSION_21
  targetCompatibility = JavaVersion.VERSION_21
}

kotlin {
  compilerOptions {
    jvmTarget.set(JvmTarget.JVM_21)
  }
}

tasks.withType<Test> {
  useJUnitPlatform()
  jvmArgs("-Djava.awt.headless=true")
}
