package com.vortx.android.ui.tv

import android.content.Context
import android.util.AtomicFile
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.UserProfile
import java.io.File
import java.io.FileNotFoundException
import java.io.InputStream
import java.nio.file.Files
import java.nio.file.LinkOption
import java.security.MessageDigest
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Device-only routing hint. The native roster, PIN check and selection handoff still own admission. */
internal object TvPinPrompt {
    fun digest(account: String, profile: String): String =
        MessageDigest.getInstance("SHA-256").digest("${account.length}:$account$profile".toByteArray())
            .joinToString("") { "%02x".format(it) }

    fun requiresChoice(marker: String, roster: AdmittedPickerRoster?) =
        marker.isNotEmpty() && roster != null && !roster.launchConfirmed

    fun target(marker: String, roster: AdmittedPickerRoster): UserProfile? {
        if (!requiresChoice(marker, roster) || roster.selectionPending ||
            marker != digest(roster.account.id, roster.activeID)) return null
        return roster.profiles.singleOrNull { it.id == roster.activeID }?.takeIf { it.hasPin }
    }

    // With no authenticated account only the presence of an opt-in matters. Never read another
    // viewer's digest to choose a target. Unreadable storage and an interrupted write stay private.
    fun protectSignedOut(files: Array<String>?) = files?.any { it.startsWith("tv-pin-prompt-") } != false

    private fun file(context: Context, account: String) =
        AtomicFile(File(context.noBackupFilesDir, "tv-pin-prompt-" + digest(account, "")))

    @Synchronized fun read(context: Context, account: String): String = try {
        val file = file(context, account)
        readMarker(file.baseFile, file::openRead) { Files.notExists(it.toPath(), LinkOption.NOFOLLOW_LINKS) }
    } catch (_: Exception) { "unavailable" }

    internal fun readMarker(base: File, open: () -> InputStream, absent: (File) -> Boolean): String = try {
        // AtomicFile restores any committed backup during open. Failure is not consent to enter.
        open().use { input ->
            val bytes = ByteArray(64)
            java.io.DataInputStream(input).readFully(bytes)
            if (input.read() < 0) String(bytes, Charsets.US_ASCII) else "unavailable"
        }
    } catch (_: FileNotFoundException) {
        if (listOf("", ".bak", ".new").all { absent(File(base.path + it)) }) "" else "unavailable"
    } catch (_: Exception) { "unavailable" }

    @Synchronized fun set(context: Context, roster: AdmittedPickerRoster, enabled: Boolean, current: () -> Boolean): Boolean {
        val marker = digest(roster.account.id, roster.activeID)
        return try {
            val file = file(context, roster.account.id)
            if (!current()) return false
            if (!enabled) {
                if (read(context, roster.account.id) != marker) return false
                file.delete()
            } else {
                val output = file.startWrite()
                try {
                    output.write(marker.toByteArray())
                    check(current())
                    file.finishWrite(output)
                } catch (failure: Exception) {
                    file.failWrite(output)
                    throw failure
                }
            }
            read(context, roster.account.id) == if (enabled) marker else ""
        } catch (_: Exception) { false }
    }
}

@Composable
internal fun rememberTvPinPrompt(context: Context, roster: AdmittedPickerRoster?): String? {
    if (roster == null) return ""
    // Selection republishes this roster as pending. Do not unmount its handoff while rereading a hint.
    var marker by remember(roster.mount, roster.account) { mutableStateOf<String?>(null) }
    LaunchedEffect(roster.mount, roster.account) {
        marker = withContext(Dispatchers.IO) { TvPinPrompt.read(context, roster.account.id) }
    }
    return marker
}


@Composable
internal fun rememberSignedOutTvPrivacy(context: Context): Boolean? {
    var restricted by remember { mutableStateOf<Boolean?>(null) }
    LaunchedEffect(context) {
        restricted = withContext(Dispatchers.IO) {
            TvPinPrompt.protectSignedOut(runCatching { context.noBackupFilesDir.list() }.getOrNull())
        }
    }
    return restricted
}
