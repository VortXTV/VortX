package com.vortx.android.ui.tv

import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import com.vortx.android.model.MetaItem

/** The artwork may retain a settled title. Playback needs a currently focused node for that title. */
internal class TvPreviewFocus {
    private var active: Any? = null
    private var title by mutableStateOf<Pair<String, String>?>(null)

    fun update(node: Any, item: MetaItem, focused: Boolean) {
        if (focused) {
            active = node
            title = item.type.id to item.id
        } else if (active === node) {
            active = null
            title = null
        }
    }

    fun owns(item: MetaItem?): Boolean = item != null && title == (item.type.id to item.id)
}

@Composable
internal fun Modifier.previewFocus(focus: TvPreviewFocus, item: MetaItem): Modifier {
    val node = remember(focus, item.type, item.id) { Any() }
    DisposableEffect(node) { onDispose { focus.update(node, item, false) } }
    return onFocusChanged { focus.update(node, item, it.hasFocus) }
}
