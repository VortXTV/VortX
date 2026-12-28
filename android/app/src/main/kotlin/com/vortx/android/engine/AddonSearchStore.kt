package com.vortx.android.engine

import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.home.HomeCatalogueSource
import com.vortx.android.model.InstalledAddon
import java.io.File
import java.io.FileOutputStream
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardCopyOption.REPLACE_EXISTING
import java.nio.file.StandardOpenOption.READ
import java.security.MessageDigest

/** An additional restriction on an already eligible catalog. Live types keep their own rules. */
internal data class AddonSearchChoice(val movies: Boolean = true, val series: Boolean = true) {
    fun allows(type: String) = when (type.lowercase()) {
        "movie" -> movies
        "series" -> series
        else -> true
    }

    companion object {
        val none = AddonSearchChoice(false, false)

        fun supported(addon: InstalledAddon): AddonSearchChoice {
            if (addon.isDisabled || !addon.hasCatalogs) return none
            val dedicated = HomeCatalogueSource.isBingeCat(addon.transportUrl)
            if (!dedicated && !HomeCatalogueSource.ordinarySearch(addon.transportUrl)) return none
            val rows = HomeCatalogueSource.parse(addon.rawDescriptorJson, dedicated, addon.transportUrl).search
                .filter { it.options == null || it.options.any { value -> value.length >= 2 } }
            return AddonSearchChoice(rows.any { it.type.equals("movie", true) }, rows.any { it.type.equals("series", true) })
        }
    }
}

internal class AddonSearchEdit(
    val snapshot: AddonManagementSnapshot, val addon: InstalledAddon, val revision: Any,
    val supported: AddonSearchChoice, val choice: AddonSearchChoice?,
)

internal class TitleSearchAccess(
    val owner: com.vortx.android.data.ContinueWatchingOwner,
    val allows: (type: String, title: String) -> Boolean,
)

/** One two-byte record in device-only storage per exact configured installation and viewer.
 * Only confirmed absence means both searches default on. Damage requires an explicit replacement. */
internal class AddonSearchStore(private val client: String, private val root: () -> File) {
    private val uncertain = mutableSetOf<String>()

    private fun key(owner: VortxNativeOwner, installation: String): String {
        val bytes = "$client\u0000${owner.scope.digest}\u0000${owner.profileID}\u0000$installation".toByteArray()
        return MessageDigest.getInstance("SHA-256").digest(bytes).toHexString()
    }

    private fun file(key: String) = File(File(root(), "addon_search"), key).toPath()

    @Synchronized fun read(owner: VortxNativeOwner, installation: String): AddonSearchChoice? {
        val key = key(owner, installation)
        if (key in uncertain) return null
        val path = file(key)
        if (Files.notExists(path.parent, NOFOLLOW_LINKS)) return AddonSearchChoice()
        check(Files.isDirectory(path.parent, NOFOLLOW_LINKS))
        if (Files.notExists(path, NOFOLLOW_LINKS)) return AddonSearchChoice()
        check(Files.isRegularFile(path, NOFOLLOW_LINKS))
        if (Files.size(path) != 2L) return null
        val bits = Files.readAllBytes(path).toString(Charsets.US_ASCII)
        if (bits.length != 2 || bits.any { it !in '0'..'1' }) return null
        return AddonSearchChoice(bits[0] == '1', bits[1] == '1')
    }

    @Synchronized fun save(owner: VortxNativeOwner, installation: String, choice: AddonSearchChoice) {
        val key = key(owner, installation)
        uncertain.add(key)
        val path = file(key)
        val directory = Files.createDirectories(path.parent)
        check(Files.isDirectory(directory, NOFOLLOW_LINKS))
        val temporary = Files.createTempFile(directory, "edit-", ".pending")
        try {
            FileOutputStream(temporary.toFile()).use {
                it.write(if (choice.movies) '1'.code else '0'.code)
                it.write(if (choice.series) '1'.code else '0'.code)
                it.fd.sync()
            }
            Files.move(temporary, path, ATOMIC_MOVE, REPLACE_EXISTING)
            FileChannel.open(directory, READ).use { it.force(true) }
            uncertain.remove(key)
            check(read(owner, installation) == choice)
        } catch (error: Exception) {
            uncertain.add(key)
            throw error
        } finally {
            Files.deleteIfExists(temporary)
        }
    }
}
