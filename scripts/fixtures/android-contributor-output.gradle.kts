// Appended to the real stageContributorJni function by test-android-native-selection.sh --recipe 1.
check(gradle.startParameter.isOffline && gradle.startParameter.isDryRun)
check(System.getenv("FIXTURE_PRIVATE_SENTINEL") == "synthetic")
val fixtureRoot = File(requireNotNull(System.getenv("VORTX_ENGINE_CORE_DIR"))).parentFile
check(fixtureRoot.name.startsWith("native-selection."))
val fixtureAbis = listOf("arm64-v8a", "armeabi-v7a", "x86_64")
val fixtureLibs = setOf("libvortx_engine.so", "libvortx_ffi.so")

fun checkSelection(mutate: ((File, File) -> Unit)? = null) {
    val work = Files.createTempDirectory(fixtureRoot.toPath(), "inventory-").toFile()
    val raw = File(work, "cargo-raw")
    val output = File(work, "cargo-jni")
    for (abi in fixtureAbis) {
        check(File(raw, abi).mkdirs())
        for (name in fixtureLibs) File(raw, "$abi/$name").writeText("$abi/$name")
    }
    if (mutate != null) {
        mutate(raw, File(work, "held"))
        val failure = runCatching { stageContributorJni(raw, output, fixtureAbis) }.exceptionOrNull()
        check(failure is IllegalArgumentException && !output.exists())
        return
    }
    stageContributorJni(raw, output, fixtureAbis)
    check(runCatching { stageContributorJni(raw, output, fixtureAbis) }.exceptionOrNull() is IllegalArgumentException)
    check(output.list()?.toSet() == fixtureAbis.toSet())
    for (abi in fixtureAbis) {
        check(File(raw, abi).list()?.toSet() == fixtureLibs)
        for (name in fixtureLibs) check(File(raw, "$abi/$name").readText() == "$abi/$name")
        check(File(output, abi).list()?.toList() == listOf("libvortx_ffi.so"))
        val copy = File(output, "$abi/libvortx_ffi.so")
        check(copy.readText() == "$abi/libvortx_ffi.so" && copy.canonicalFile == copy)
        check(!Files.isSameFile(copy.toPath(), File(raw, "$abi/libvortx_ffi.so").toPath()))
    }
}

checkSelection()
checkSelection { raw, _ -> check(File(raw, "x86").mkdir()) }
checkSelection { raw, held -> Files.move(File(raw, "x86_64").toPath(), held.toPath()) }
checkSelection { raw, _ -> File(raw, "x86_64/extra.so").writeText("unexpected") }
for (name in fixtureLibs) {
    checkSelection { raw, held -> Files.move(File(raw, "x86_64/$name").toPath(), held.toPath()) }
    checkSelection { raw, _ -> File(raw, "x86_64/$name").writeText("") }
    checkSelection { raw, held ->
        val file = File(raw, "x86_64/$name")
        Files.move(file.toPath(), held.toPath())
        check(file.mkdir())
    }
}
for (entry in listOf("", "x86_64", "x86_64/libvortx_ffi.so", "x86_64/libvortx_engine.so")) {
    checkSelection { raw, held ->
        val path = File(raw, entry).toPath()
        Files.move(path, held.toPath())
        Files.createSymbolicLink(path, held.toPath())
    }
}
println("native-selection: isolated cargo output checks passed")
