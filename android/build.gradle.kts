import org.gradle.process.ExecOperations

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
interface Processes {
    @get:javax.inject.Inject
    val operations: ExecOperations
}

// The drag and drop plugins (super_native_extensions, irondash_engine_context)
// were made for older build tools. Remove this once they support Gradle 9.
// Must come before evaluationDependsOn.
subprojects {
    // They call project.exec, which Gradle 9 no longer has.
    val processes = objects.newInstance<Processes>().operations
    extra["exec"] = KotlinClosure1<groovy.lang.Closure<*>, Any>({
        val configure = this
        processes.exec {
            configure.delegate = this
            configure.resolveStrategy = groovy.lang.Closure.DELEGATE_FIRST
            configure.call(this)
        }
    })
    // They ask for an older Android SDK than their own dependencies accept.
    afterEvaluate {
        extensions.findByType(com.android.build.api.dsl.LibraryExtension::class.java)?.apply {
            if ((compileSdk ?: 0) < 36) compileSdk = 36
        }
    }
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
