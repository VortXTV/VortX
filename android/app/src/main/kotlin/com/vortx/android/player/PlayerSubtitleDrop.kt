package com.vortx.android.player

import android.app.Activity
import android.content.ContentResolver
import android.net.Uri
import android.provider.OpenableColumns
import android.view.DragAndDropPermissions
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.border
import androidx.compose.foundation.draganddrop.dragAndDropTarget
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Subtitles
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draganddrop.DragAndDropEvent
import androidx.compose.ui.draganddrop.DragAndDropTarget
import androidx.compose.ui.draganddrop.mimeTypes
import androidx.compose.ui.draganddrop.toAndroidDragEvent
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.vortx.android.R
import com.vortx.android.player.subtitles.SubtitleFileDrop
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import com.vortx.android.ui.theme.GlassIcon
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.vortxPlayerGlass
import java.util.concurrent.atomic.AtomicBoolean

/**
 * A subtitle document the viewer hands the player (design S6): one picked from the subtitle list's Add subtitle file
 * row, or one dropped on the player. Both go through the same import, which reads it off the main thread.
 */
internal interface OwnSubtitleDocument {
    /** The file read by [readDocument], exactly as a picked file is; null when there is nothing to read. */
    fun read(resolver: ContentResolver, readDocument: (Uri) -> ViewerSubtitleFile.Result): ViewerSubtitleFile.Result?

    /** Gives back anything the document holds; called once the import ends, however it ends. */
    fun release() = Unit
}

/** A document the system picker returned: always read, whatever it is called (its content decides). */
internal class PickedSubtitleFile(private val uri: Uri) : OwnSubtitleDocument {
    override fun read(
        resolver: ContentResolver,
        readDocument: (Uri) -> ViewerSubtitleFile.Result,
    ): ViewerSubtitleFile.Result = readDocument(uri)
}

/**
 * The player surface as a drop target for the viewer's own subtitle file (design S6): a file dragged from another
 * app on a tablet, a foldable, a Chromebook or a phone in split screen. Android TV has no drag and drop, so the TV
 * player never installs it. [hovering] lights the hint while a drag that may hold a subtitle file is over the player.
 */
internal class SubtitleFileDropTarget(
    private val activity: () -> Activity?,
    private val onDropped: (OwnSubtitleDocument) -> Unit,
) : DragAndDropTarget {
    var hovering by mutableStateOf(false)
        private set

    override fun onEntered(event: DragAndDropEvent) { hovering = true }
    override fun onExited(event: DragAndDropEvent) { hovering = false }
    override fun onEnded(event: DragAndDropEvent) { hovering = false }

    /**
     * Takes the shared documents of the drop, at most [SubtitleFileDrop.MAX_ITEMS], and asks for the read grant the
     * drop carries while the drop is still live; their names are read later, off the main thread. A drop with no
     * shared document (selected text, a link) takes nothing and says nothing.
     */
    override fun onDrop(event: DragAndDropEvent): Boolean {
        hovering = false
        val drag = event.toAndroidDragEvent()
        val clip = drag.clipData ?: return false
        val uris = SubtitleFileDrop.candidates((0 until clip.itemCount).map { clip.getItemAt(it).uri?.toString() })
            .map(Uri::parse)
        if (uris.isEmpty()) return false
        // Another app's document is readable only under the grant the drop carries. None is needed for a document
        // this app can already read, so a missing grant is not a refusal.
        val grant = runCatching { activity()?.requestDragAndDropPermissions(drag) }.getOrNull()
        onDropped(DroppedSubtitleFile(uris, grant))
        return true
    }
}

/** The documents of one drop and the read grant it came with, given back once, as soon as the file was read. */
internal class DroppedSubtitleFile(
    private val uris: List<Uri>,
    private val grant: DragAndDropPermissions?,
) : OwnSubtitleDocument {
    private val released = AtomicBoolean(false)

    /**
     * Off the main thread: the first document named like a subtitle file, read by [readDocument] exactly as a picked
     * file is; null (nothing read, nothing said) when none is. The grant is given back however the read ends.
     */
    override fun read(
        resolver: ContentResolver,
        readDocument: (Uri) -> ViewerSubtitleFile.Result,
    ): ViewerSubtitleFile.Result? =
        SubtitleFileDrop.readFirst(uris, nameOf = { droppedName(resolver, it) }, read = readDocument,
            release = ::release)

    override fun release() {
        if (released.compareAndSet(false, true)) runCatching { grant?.release() }
    }
}

/** The name the sharing app gives a document, else the last part of its address; never logged or kept. */
private fun droppedName(resolver: ContentResolver, uri: Uri): String? {
    val shown = try {
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { row ->
            if (!row.moveToFirst()) return@use null
            row.getColumnIndex(OpenableColumns.DISPLAY_NAME).takeIf { it >= 0 && !row.isNull(it) }?.let(row::getString)
        }
    } catch (_: Exception) {
        null
    }
    return shown?.takeIf { it.isNotBlank() } ?: uri.lastPathSegment
}

/**
 * The drop layer over the whole player: it takes a dropped subtitle file while [enabled] and shows the hint while one
 * hovers. It has no pointer input, so every tap and gesture still reaches the player beneath it. Its own composable
 * because PlayerScreen's generated method is at the JVM size limit. The latest [onDropped] and [activity] are used
 * when a drop lands.
 */
@Composable
internal fun BoxScope.SubtitleFileDropLayer(
    enabled: Boolean,
    activity: Activity?,
    onDropped: (OwnSubtitleDocument) -> Unit,
    emberAccent: Color,
) {
    val latestActivity by rememberUpdatedState(activity)
    val latestOnDropped by rememberUpdatedState(onDropped)
    val target = remember { SubtitleFileDropTarget({ latestActivity }) { latestOnDropped(it) } }
    Box(Modifier.matchParentSize().subtitleFileDrop(target, enabled)) {
        SubtitleFileDropHint(visible = enabled && target.hovering, emberAccent = emberAccent)
    }
}

/** The player surface takes a dropped subtitle file while [enabled]; otherwise the modifier is left as it is. */
internal fun Modifier.subtitleFileDrop(target: SubtitleFileDropTarget, enabled: Boolean): Modifier =
    if (!enabled) this else dragAndDropTarget(
        shouldStartDragAndDrop = { event -> SubtitleFileDrop.mayCarry(event.mimeTypes()) },
        target = target,
    )

/**
 * The hint a drag shows over the player: an accent frame round the picture and a glass card in the middle, in the
 * same treatment as the player's other pills. Announced once when it appears.
 */
@Composable
internal fun BoxScope.SubtitleFileDropHint(visible: Boolean, emberAccent: Color) {
    AnimatedVisibility(visible = visible, enter = fadeIn(), exit = fadeOut(), modifier = Modifier.matchParentSize()) {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(12.dp)
                .border(2.dp, emberAccent, RoundedCornerShape(16.dp)),
            contentAlignment = Alignment.Center,
        ) {
            val hint = stringResource(R.string.subtitle_drop_hint)
            Column(
                modifier = Modifier
                    .vortxPlayerGlass(shape = RoundedCornerShape(12.dp), tint = emberAccent)
                    .padding(horizontal = 20.dp, vertical = 14.dp)
                    .semantics { liveRegion = LiveRegionMode.Polite },
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                GlassIcon(Icons.Filled.Subtitles, contentDescription = null, tint = Color.White,
                    size = 28.dp)
                Text(
                    style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
                    text = hint,
                    color = Color.White,
                    fontWeight = FontWeight.SemiBold,
                    fontSize = 15.sp,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.padding(top = 6.dp),
                )
            }
        }
    }
}
