@file:Suppress("PropertyName", "VariableNaming")

import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import org.jetbrains.kotlin.gradle.tasks.KotlinCompile
import java.util.zip.ZipFile as DiagZipFile // TEMPORARY diagnostic
import java.lang.ProcessBuilder as DiagProcessBuilder // TEMPORARY diagnostic

plugins {
    alias(libs.plugins.fabric.loom)
    alias(libs.plugins.kotlin.jvm)
    alias(libs.plugins.kotlinx.serialization)
}

group = property("maven_group")!!
version = property("mod_version")!!
base.archivesName.set(property("archives_base_name") as String)

val modid: String by project
val mod_name: String by project

repositories {
    mavenCentral()
}

dependencies {
    minecraft("com.mojang:minecraft:${libs.versions.minecraft.get()}")
    implementation("net.fabricmc:fabric-loader:${libs.versions.fabric.loader.get()}")
    implementation("net.fabricmc.fabric-api:fabric-api:${libs.versions.fabric.api.get()}")
    implementation("net.fabricmc:fabric-language-kotlin:${libs.versions.fabric.language.kotlin.get()}")
}

loom {
    runs {
        create("TestWorld") {
            client()
            ideConfigGenerated(true)
            runDir("run")
            programArgs("--quickPlaySingleplayer", "test")
        }
    }
}

tasks {
    val targetJavaVersion = 25

    withType<JavaCompile> {
        options.encoding = "UTF-8"
        options.release.set(targetJavaVersion)
    }

    withType<KotlinCompile> {
        compilerOptions {
            jvmTarget.set(JvmTarget.JVM_25)
        }
    }

    java {
        toolchain.languageVersion.set(JavaLanguageVersion.of(targetJavaVersion))
        withSourcesJar()
    }

    processResources {
        inputs.property("version", project.version)
        filesMatching("fabric.mod.json") {
            expand("version" to project.version)
        }
    }

    jar {
        from("LICENSE") {
            rename { "${it}_${base.archivesName.get()}" }
        }
    }
}

// TEMPORARY diagnostic for the 26.4 port: prints block-sound API signatures. Remove before merge.
tasks.named("compileKotlin") {
    doFirst {
        val javap = File(System.getProperty("java.home"), "bin/javap").absolutePath
        val jars = project.configurations.getByName("compileClasspath").files.filter { it.name.contains("minecraft") }
        println("DIAG jars: " + jars.joinToString { it.name })
        for (jar in jars) {
            val names = DiagZipFile(jar).use { z ->
                z.entries().asSequence().map { it.name }
                    .filter { it.endsWith(".class") && (it.contains("Sound") || it.endsWith("/BlockItem.class") || it.endsWith("BlockBehaviour\$BlockStateBase.class")) && it.startsWith("net/minecraft/") }
                    .map { it.removeSuffix(".class").replace('/', '.') }.toList()
            }
            println("DIAG classes in ${jar.name}: " + names.joinToString())
            val wanted = names.filter { n: String -> listOf("SoundSet", "BlockSounds", "SoundType", "BlockItem", "BlockStateBase").any { n.contains(it) } }
            if (wanted.isNotEmpty()) {
                val p = DiagProcessBuilder(listOf(javap, "-cp", jar.absolutePath) + wanted).redirectErrorStream(true).start()
                p.inputStream.bufferedReader().lineSequence()
                                        .filter { l: String -> l.contains("class ") || l.contains("interface ") || l.contains("record ") || l.contains("Sound", true) || l.contains("pitch") || l.contains("volume") || l.contains("Holder") }
                    .forEach { println("DIAG $it") }
                p.waitFor()
            }
        }
    }
}
