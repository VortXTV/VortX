package com.vortx.android.party

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.KeyStore
import java.security.MessageDigest
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** One optional preference per local viewer, independent of the host reservation and room secrets. */
internal class WatchPartyNicknameStore(
    private val viewer: WatchPartyOwnerStamp,
    private val noBackup: () -> File,
    private val key: (Boolean) -> SecretKey = ::partyNicknameKey,
) {
    private val binding = WatchPartyWire.encodeUrl(MessageDigest.getInstance("SHA-256").digest(
        "vortx/watch-party/nickname/v1\n${viewer.accountId.length}:${viewer.accountId}${viewer.profileId}".toByteArray()))
    private fun path() = File(noBackup(), "watch-party-nickname-$binding.sealed").toPath()

    fun allowed(raw: String) = WatchPartyNickname.canonical(raw)?.takeIf(viewer::allowsChatText)

    fun read(): String? = synchronized(lock) {
        val file = path()
        if (Files.notExists(file)) return@synchronized null
        require(Files.size(file) in 29L..76L) // 12-byte IV, 1–48 bytes of text and the 16-byte tag
        val sealed = Files.readAllBytes(file)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(false), GCMParameterSpec(128, sealed, 0, 12))
        cipher.updateAAD(binding.toByteArray())
        val plain = cipher.doFinal(sealed, 12, sealed.size - 12)
        try {
            val name = plain.decodeToString(throwOnInvalidSequence = true)
            require(allowed(name) == name)
            name
        } finally { plain.fill(0) }
    }

    fun write(name: String?): Unit = synchronized(lock) {
        val file = path()
        val pending = file.resolveSibling("${file.fileName}.new")
        if (name == null) {
            Files.deleteIfExists(pending)
            Files.deleteIfExists(file)
            return@synchronized
        }
        require(allowed(name) == name)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key(true))
        require(cipher.iv.size == 12)
        cipher.updateAAD(binding.toByteArray())
        val plain = name.toByteArray()
        try {
            Files.write(pending, cipher.iv + cipher.doFinal(plain))
            Files.move(pending, file, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } finally {
            plain.fill(0)
            Files.deleteIfExists(pending)
        }
        Unit
    }

    private companion object { val lock = Any() }
}

private fun partyNicknameKey(create: Boolean): SecretKey {
    val alias = "vortx-watch-party-nickname-v1"
    val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    if (store.containsAlias(alias)) return requireNotNull(store.getKey(alias, null) as? SecretKey)
    check(create)
    return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
        init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setRandomizedEncryptionRequired(true).setKeySize(256).build())
        generateKey()
    }
}
