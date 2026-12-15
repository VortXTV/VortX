package com.vortx.android.backup

import com.vortx.android.backup.SettingsBackup.BackupValue
import com.vortx.android.backup.SettingsBackup.SettingType
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.profile.ContinueWatchingOwnerGate
import com.vortx.android.profile.localSettingsBackupInput
import com.vortx.android.profile.withLocalSettingsRestoreAdmission
import com.vortx.android.sources.SourcePreferencesStore
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.atomic.AtomicBoolean

// Same document ceiling as account files. Never trust a provider's reported size.
private const val MAX_SETTINGS_BYTES = 10 * 1024 * 1024

internal fun InputStream.readSettingsDocument(checkActive: () -> Unit): ByteArray {
    val output = ByteArrayOutputStream()
    val buffer = ByteArray(8192)
    while (true) {
        checkActive()
        val n = read(buffer, 0, minOf(buffer.size, MAX_SETTINGS_BYTES + 1 - output.size()))
        if (n < 0) return output.toByteArray()
        if (n == 0 || output.size() + n > MAX_SETTINGS_BYTES) throw IOException()
        output.write(buffer, 0, n)
    }
}

// A local file is plaintext and untrusted. The account codec also carries unrelated keys for
// cross-platform compatibility, so its generic pass-through is not a file permission.
private fun fileType(key: String, badgeKeys: Set<String>): SettingType? {
    if (key in badgeKeys) return when (key.substringBeforeLast('.')) {
        "vortx.streams.badgeStyleChooserSeen" -> SettingType.BOOL
        "vortx.streams.badgeStyle", "vortx.streams.badgeTints" -> SettingType.STRING
        else -> null
    }
    if (!SettingsBackup.isSyncable(key)) return null
    return when (key) {
        "stremiox.seekStep", SourcePreferencesStore.DEFAULT_SORT_KEY, TrackPreferencesStore.KEY_MATCH_AUDIO_SUB -> SettingType.STRING
        "stremiox.playerVolume" -> SettingType.FLOAT
        "stremiox.playerMuted", "stremiox.loudnessNormalization", "vortx.streams.compactLabels" -> SettingType.BOOL
        else -> SettingsBackup.SYNCABLE_SETTING_TYPES[key]
    }
}

private fun supportedString(key: String, value: String): Boolean = when (key) {
    SourcePreferencesStore.DEFAULT_SORT_KEY -> value == "best" || value == "size" || value == "seeders"
    TrackPreferencesStore.KEY_MATCH_AUDIO_SUB -> value == "0" || value == "1"
    else -> true
}

internal fun makeLocalSettingsBackup(all: Map<String, *>, bundleId: String, badgeKeys: Set<String>): ByteArray? {
    val allowed = localSettingsBackupInput(true, all).filter { (key, value) ->
        when (fileType(key, badgeKeys)) {
            SettingType.BOOL -> value is Boolean
            SettingType.INT -> value is Int
            SettingType.FLOAT -> value is Float && value.isFinite()
            SettingType.STRING, SettingType.JSON_STRING_ARRAY -> value is String && supportedString(key, value)
            SettingType.STRING_SET -> value is Set<*> && value.all { it is String }
            null -> false
        }
    }
    return SettingsBackup.makeBackup(allowed, bundleId, badgeKeys = badgeKeys)
        ?.takeIf { it.size <= MAX_SETTINGS_BYTES }
}

/** One chooser launch, including the original account, profile and badge namespace. */
internal class SettingsRestoreRequest(
    badgeKeys: Set<String>,
    private val admitAccount: (() -> Boolean) -> Boolean,
    private val viewerCurrent: () -> Boolean,
) {
    private val badgeKeys = badgeKeys.toSet()
    private val revision = ContinueWatchingOwnerGate.serialized { it }
    private val opened = AtomicBoolean(false)

    private fun withViewer(action: () -> Boolean): Boolean = ContinueWatchingOwnerGate.serialized {
        it == revision && admitAccount { viewerCurrent() && action() }
    }

    fun isCurrent(): Boolean = withViewer { true }

    fun review(read: () -> ByteArray): SettingsRestorePreview? {
        if (!opened.compareAndSet(false, true) || !isCurrent()) return null
        // Do not hold an owner lock across provider IO or parsing. Count actual fields, never keyCount.
        val source = SettingsBackup.localFileSource(read()) ?: return null
        return withLocalSettingsRestoreAdmission(true, source.keys) {
            val values = linkedMapOf<String, BackupValue>()
            for ((key, value) in SettingsBackup.restoreFields(source, badgeKeys)) {
                val accepted = when (fileType(key, badgeKeys)) {
                    SettingType.BOOL -> value as? BackupValue.Bool
                    SettingType.INT -> {
                        // An older backup without an Android type manifest decodes integers as Long.
                        val raw = source[key] as? Long ?: continue
                        if (raw !in Int.MIN_VALUE..Int.MAX_VALUE) continue
                        BackupValue.IntValue(raw.toInt())
                    }
                    SettingType.FLOAT -> (value as? BackupValue.FloatValue)?.takeIf { it.value.isFinite() }
                    SettingType.STRING, SettingType.JSON_STRING_ARRAY ->
                        (value as? BackupValue.Str)?.takeIf { supportedString(key, it.value) }
                    SettingType.STRING_SET -> value as? BackupValue.StrSet
                    null -> null
                }
                if (accepted != null) values[key] = accepted
            }
            val skipped = source.keys.filter { it != SettingsBackup.BACKUP_TYPES_KEY && it !in values }
            val invalid = skipped.count { fileType(it, badgeKeys) != null }
            if (isCurrent()) SettingsRestorePreview(values, skipped.size, invalid, ::withViewer) else null
        }
    }
}

/** Only fixed category labels and counts are presentable. The exact reviewed values stay private. */
internal class SettingsRestorePreview(
    private val values: Map<String, BackupValue>,
    val skipped: Int,
    invalid: Int,
    private val withViewer: (() -> Boolean) -> Boolean,
) {
    private val consumed = AtomicBoolean(false)
    val accepted = values.size
    val summary = buildString {
        if (accepted == 0) appendLine("No supported settings to restore.")
        else appendLine("Settings to replace ($accepted)")
        val categories = values.keys.groupingBy { key ->
            when {
                key.startsWith("vortx.streams.badge") -> "Source badges"
                key == SourcePreferencesStore.DEFAULT_SORT_KEY -> "Source list order"
                key.startsWith("stremiox.theme.") || key.startsWith("stremiox.catalog.") ||
                    key == "vortx.streams.compactLabels" -> "Appearance"
                key.startsWith("stremiox.sync.") -> "Sync preferences"
                key == "stremiox.languageOverride" -> "App language"
                key.startsWith("vortx.") && !key.startsWith("vortx.player.") &&
                    !key.startsWith("vortx.stillWatching") -> "Home, Discover and details"
                else -> "Player and playback"
            }
        }.eachCount()
        for ((label, count) in categories) appendLine("• $label ($count)")
        append("\nSkipped fields ($skipped)")
        if (skipped > invalid) append("\n• Unsupported or protected (${skipped - invalid})")
        if (invalid > 0) append("\n• Invalid format ($invalid)")
        append("\n\nAll other settings will stay as they are.")
    }

    fun isCurrent(): Boolean = !consumed.get() && withViewer { true }

    override fun toString() = "SettingsRestorePreview"

    fun discard() { consumed.set(true) }

    fun confirm(write: (Map<String, BackupValue>) -> Boolean): Boolean =
        consumed.compareAndSet(false, true) && accepted > 0 && withViewer { write(values) }
}
