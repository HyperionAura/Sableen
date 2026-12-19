allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

// media_kit_video 2.0.1 overwrites the old Surface reference on resize and
// treats a recycled JNI handle as already deleted. Apply the ownership fix to
// the build copy only. Keep the plugin's five-second grace period for libmpv.
subprojects {
    if (name == "media_kit_video" && file("../pubspec.yaml").readLines().any { it.trim() == "version: 2.0.1" }) {
        val original = file("src/main/java/com/alexmercerind/media_kit_video/VideoOutput.java")
        val videoOutput = tasks.register<Sync>("prepareSableenVideoOutput") {
            from(original)
            into(layout.buildDirectory.dir("generated/sableenVideoOutput"))
            filteringCharset = "UTF-8"
            filter { line: String ->
                when (line.trim()) {
                    "wid = newGlobalObjectRef(surfaceProducer.getSurface());" -> """
                        final long previous = wid;
                        ${line.trim()}
                        deletedGlobalObjectRefs.remove(wid);
                        if (previous != 0) {
                            handler.postDelayed(() -> deleteGlobalObjectRef(previous), 5000);
                        }
                    """.trimIndent()
                    "final long widReference = wid;" -> "$line\n                wid = 0;"
                    else -> line
                }
            }
        }
        // AGP sets the source collection when it creates each variant.
        val javaCompiles = tasks.withType<JavaCompile>()
        gradle.projectsEvaluated {
            javaCompiles.configureEach {
                dependsOn(videoOutput)
                exclude { it.file == original }
                source(videoOutput)
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
