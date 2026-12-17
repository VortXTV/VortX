package com.vortx.android.player.subtitles

import com.vortx.android.player.PlayerSubtitleSelection
import com.vortx.android.player.subtitles.ViewerSubtitleFile.Result.Loaded
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Main-thread owner of the picker, read and optional track choice for one playback session. */
internal class SubtitleFileImport(private val slot: PickerSlot = PickerSlot()) {
    // One activity-result launcher can have only one outstanding result. Retiring the playback
    // owner or accepting a drop discards the receipt but cannot consume that system callback.
    class PickerSlot(var busy: Boolean = false)
    class Request(val selection: PlayerSubtitleSelection)
    class Prompt(val tracks: List<Loaded>) {
        internal val answer = CompletableDeferred<Loaded?>()
    }

    private var latest: Request? = null
    private var picker: Request? = null
    private val offered = MutableStateFlow<Prompt?>(null)
    val pending = offered.asStateFlow()

    fun clear() {
        latest = null
        picker = null
        offered.value?.let { answer(it, null) }
    }

    fun start(selection: PlayerSubtitleSelection?): Request? {
        clear()
        return selection?.let(::Request).also { latest = it }
    }

    fun openPicker(selection: PlayerSubtitleSelection?): Boolean {
        if (slot.busy || selection == null) return false
        picker = start(selection)
        slot.busy = true
        return true
    }

    fun takePicker(): Request? {
        slot.busy = false
        return picker.also { picker = null }
    }

    fun current(request: Request, stillSelected: (PlayerSubtitleSelection) -> Boolean): Boolean =
        latest === request && stillSelected(request.selection)

    suspend fun choose(request: Request, file: ViewerSubtitleFile.Result.Choices): Loaded? {
        if (latest !== request || offered.value != null) return null
        val prompt = Prompt(file.tracks)
        offered.value = prompt
        return try {
            prompt.answer.await().takeIf { latest === request }
        } finally {
            if (offered.value === prompt) offered.value = null
        }
    }

    fun answer(prompt: Prompt, track: Loaded?) {
        if (offered.value !== prompt || (track != null && prompt.tracks.none { it === track })) return
        offered.value = null
        prompt.answer.complete(track)
    }
}
