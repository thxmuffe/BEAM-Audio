plugins { id("com.android.application") version "9.5.3" }

val core = file("../../..")
val prepared = core.resolve("builds/intermediates/Android")
val bridge = core.resolve("src/Apps/bridge/platforms/Android")
val abis = mapOf("arm64-v8a" to "arm64", "x86_64" to "x86_64")
layout.buildDirectory = prepared.resolve("host/build")

android {
    namespace = "org.beamaudio.runtimehost"
    compileSdk = 36
    buildToolsVersion = "36.0.0"
    ndkVersion = "28.2.13676358"
    defaultConfig {
        applicationId = "org.beamaudio.runtimehost"
        minSdk = 28
        targetSdk = 36
        versionCode = 1
        versionName = "1"
        ndk { abiFilters += abis.keys }
        externalNativeBuild { cmake { arguments += "-DANDROID_STL=c++_static" } }
    }
    externalNativeBuild {
        cmake {
            path = bridge.resolve("CMakeLists.txt")
            version = "3.31.6"
            buildStagingDirectory = prepared.resolve("host/cxx")
        }
    }
    sourceSets["main"].kotlin.directories += bridge.path
    // erl_child_setup is started as a program, so it must be a real file on the device.
    packaging { jniLibs { useLegacyPackaging = true } }
}

/** Copies files to the given names in a folder that the Android plugin packages. */
abstract class PlaceFiles : DefaultTask() {
    @get:InputFiles abstract val files: ConfigurableFileCollection
    @get:Input abstract val names: ListProperty<String>
    @get:OutputDirectory abstract val output: DirectoryProperty
    @TaskAction fun run() = files.files.zip(names.get()).forEach { (file, name) ->
        file.copyTo(output.get().file(name).asFile, overwrite = true)
    }
}
// The program Erlang starts, named like a library so that Android installs it.
val helpers = tasks.register<PlaceFiles>("helperPrograms") {
    files.from(abis.values.map { prepared.resolve("otp-$it/erts-17.1.1/bin/erl_child_setup") })
    names = abis.keys.map { "$it/liberl_child_setup.so" }
}
// The prepared modules are the same for both processors.
val runtimeArchive = tasks.register<Zip>("runtimeArchive") {
    from(prepared.resolve("Resources-arm64/runtime"))
    archiveFileName = "runtime.zip"
    destinationDirectory = layout.buildDirectory.dir("runtime")
}
val runtimeAssets = tasks.register<PlaceFiles>("runtimeAssets") {
    files.from(runtimeArchive)
    names = listOf("runtime.zip")
}
androidComponents.onVariants { variant ->
    variant.sources.jniLibs?.addGeneratedSourceDirectory(helpers, PlaceFiles::output)
    variant.sources.assets?.addGeneratedSourceDirectory(runtimeAssets, PlaceFiles::output)
}
