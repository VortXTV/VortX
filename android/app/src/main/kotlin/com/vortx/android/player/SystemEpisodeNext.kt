package com.vortx.android.player

import androidx.media3.common.C
import androidx.media3.common.Player

/** The in-memory manual destination and the exact decoder load and seek that offered it. */
internal data class SystemNextOffer<E>(val episode: E, val load: Long, val seekRevision: Long)

/** Confined to the session looper. An old command cannot adopt a replacement destination. */
internal class SystemEpisodeNext<E> {
    private var retired = false
    private var published: SystemNextOffer<E>? = null
    var token: Any? = null
        private set

    fun publish(offer: SystemNextOffer<E>?): Any? {
        if (retired || published == offer) return token
        published = offer
        token = offer?.let { Any() }
        return token
    }

    fun dispatch(current: SystemNextOffer<E>?, play: (E) -> Unit): Boolean {
        val offer = published ?: return false
        if (offer != current) return false
        publish(null)
        play(offer.episode)
        return true
    }

    fun retire() {
        publish(null)
        retired = true
    }
}

/** Media3 delivers this exact command even when the sole timeline item has no queue successor. */
internal fun isSystemNextSeek(index: Int, positionMs: Long, command: Int): Boolean =
    command == Player.COMMAND_SEEK_TO_NEXT && index == C.INDEX_UNSET && positionMs == C.TIME_UNSET
