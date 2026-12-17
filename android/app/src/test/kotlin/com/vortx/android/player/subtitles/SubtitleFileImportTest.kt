package com.vortx.android.player.subtitles

import com.vortx.android.player.SubtitleSelectionAuthority
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class SubtitleFileImportTest {
    private val owner = SubtitleSelectionAuthority().apply { beginSource() }
    private val imports = SubtitleFileImport()
    private fun tracks(): ViewerSubtitleFile.Result.Choices {
        val data = "<sami><body><sync start=0><p class=A>One<p class=B>Two</body></sami>"
        return ViewerSubtitleFile.load(data.toByteArray(), "movie.smi") as ViewerSubtitleFile.Result.Choices
    }

    @Test fun noImplicitFirstChoiceAndOnlyTheOfferedObjectIsAccepted() = runBlocking {
        assertTrue(imports.openPicker(owner.capture()))
        val request = imports.takePicker()!!
        assertNull(imports.takePicker())
        val file = tracks()
        val picked = async(start = CoroutineStart.UNDISPATCHED) { imports.choose(request, file) }
        val prompt = imports.pending.value!!
        imports.answer(prompt, tracks().tracks.last())
        assertFalse(picked.isCompleted)
        imports.answer(prompt, file.tracks.last())
        assertSame(file.tracks.last(), picked.await())
        assertNull(imports.pending.value)
        assertTrue(imports.current(request, owner::isCurrent))
    }

    @Test fun dismissOrRetireCancelsTheOfferWithoutChangingTheSelection() = runBlocking {
        val original = owner.capture()
        for (retire in listOf(false, true)) {
            val request = imports.start(original)!!
            val pending = async(start = CoroutineStart.UNDISPATCHED) { imports.choose(request, tracks()) }
            val prompt = imports.pending.value!!
            if (retire) imports.clear() else imports.answer(prompt, null)
            imports.answer(prompt, prompt.tracks.first())
            assertNull(pending.await())
            assertNull(imports.pending.value)
            assertSame(original, owner.capture())
        }
    }

    @Test fun laterDropRetiresOldPickerReadAndChoiceEvenOnSameMedia() = runBlocking {
        assertTrue(imports.openPicker(owner.capture()))
        val old = imports.start(owner.capture())!!
        assertNull(imports.takePicker())
        val open = async(start = CoroutineStart.UNDISPATCHED) { imports.choose(old, tracks()) }
        val stale = imports.pending.value!!
        val newer = imports.start(owner.capture())!!
        assertNull(open.await())
        assertNull(imports.choose(old, tracks()))
        val current = async(start = CoroutineStart.UNDISPATCHED) { imports.choose(newer, tracks()) }
        imports.answer(stale, stale.tracks.first())
        assertFalse(current.isCompleted)
        val latest = imports.pending.value!!
        imports.answer(latest, latest.tracks.first())
        assertSame(latest.tracks.first(), current.await())
        assertFalse(imports.current(old, owner::isCurrent))
        assertTrue(imports.current(newer, owner::isCurrent))
        owner.beginChoice()
        assertFalse(imports.current(newer, owner::isCurrent))
    }

    @Test fun aLatePickerResponseCannotConsumeAReplacementOrCancelANewerDrop() {
        assertTrue(imports.openPicker(owner.capture()))
        owner.beginChoice()
        assertFalse(imports.openPicker(owner.capture()))
        assertFalse(imports.current(imports.takePicker()!!, owner::isCurrent))
        assertTrue(imports.openPicker(owner.capture()))
        val drop = imports.start(owner.capture())!!
        assertFalse(imports.openPicker(owner.capture()))
        assertNull(imports.takePicker())
        assertTrue(imports.current(drop, owner::isCurrent))
        assertTrue(imports.openPicker(owner.capture()))
        assertTrue(imports.current(imports.takePicker()!!, owner::isCurrent))
    }

    @Test fun theLauncherOutlivesOneEpisodeAndSavesOnlyItsBusyFlagOnRecreation() {
        val slot = SubtitleFileImport.PickerSlot()
        val first = SubtitleFileImport(slot)
        assertTrue(first.openPicker(owner.capture()))
        first.clear()
        owner.beginSource()
        val next = SubtitleFileImport(slot)
        assertFalse(next.openPicker(owner.capture()))
        assertNull(next.takePicker())
        assertTrue(next.openPicker(owner.capture()))
        val restored = SubtitleFileImport(SubtitleFileImport.PickerSlot(slot.busy))
        assertFalse(restored.openPicker(owner.capture()))
        assertNull(restored.takePicker())
        assertTrue(restored.openPicker(owner.capture()))
        assertTrue(restored.current(restored.takePicker()!!, owner::isCurrent))
    }

    @Test fun switchedEpisodeOrRetiredEngineCannotReceiveAnEarlierPickerResult() {
        assertTrue(imports.openPicker(owner.capture()))
        owner.beginSource()
        assertFalse(imports.current(imports.takePicker()!!, owner::isCurrent))
        assertNull(SubtitleFileImport().takePicker())
        owner.retire()
        assertFalse(imports.openPicker(owner.capture()))
        assertNull(imports.takePicker())
    }
}
