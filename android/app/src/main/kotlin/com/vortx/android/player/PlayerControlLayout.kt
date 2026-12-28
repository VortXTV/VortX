package com.vortx.android.player

/** Only shortcuts to existing sheets can move. Back, More, transport and host-owned actions stay put. */
internal enum class PlayerShortcut(val id: String, val sheet: ControlSheet) {
    SOURCES("sources", ControlSheet.SOURCES),
    AUDIO("audio", ControlSheet.AUDIO),
    SUBTITLES("subtitles", ControlSheet.SUBTITLE),
    QUALITY("quality", ControlSheet.QUALITY),
    EPISODES("episodes", ControlSheet.EPISODES),
    VOLUME("volume", ControlSheet.VOLUME),
    INFO("info", ControlSheet.INFO),
    SPEED("speed", ControlSheet.SPEED),
    CHAPTERS("chapters", ControlSheet.CHAPTERS),
    ASPECT("aspect", ControlSheet.VIDEO),
    SHARE("share", ControlSheet.SHARE),
    SLEEP("sleep", ControlSheet.SLEEP),
}

/** Save just the ordered pins. New controls automatically remain available in their usual menus. */
@ConsistentCopyVisibility
internal data class PlayerControlLayout private constructor(val pinned: List<PlayerShortcut>) {
    fun encode() = pinned.joinToString(",", prefix = PREFIX) { it.id }

    fun toggle(action: PlayerShortcut) = PlayerControlLayout(
        if (action in pinned) pinned - action else pinned.take(LIMIT - 1) + action,
    )

    fun move(action: PlayerShortcut, offset: Int): PlayerControlLayout {
        val from = pinned.indexOf(action)
        val to = from + offset
        if (from < 0 || to !in pinned.indices) return this
        return PlayerControlLayout(pinned.toMutableList().apply { add(to, removeAt(from)) })
    }

    fun toolbar(available: (PlayerShortcut) -> Boolean) = pinned.filter(available)

    // The timer already has a permanent home in More > Player settings.
    fun more(available: (PlayerShortcut) -> Boolean) = PlayerShortcut.entries.filter {
        it !in pinned && it != PlayerShortcut.SLEEP && available(it)
    }

    /** A delayed click must still belong to the visible menu and the current video. */
    fun activate(
        action: PlayerShortcut,
        current: ControlSheet,
        available: (PlayerShortcut) -> Boolean,
        episodes: () -> ControlSheet,
        open: (ControlSheet) -> Unit,
    ) {
        val shown = when (current) {
            ControlSheet.NONE -> action in pinned
            ControlSheet.MORE -> action !in pinned && action != PlayerShortcut.SLEEP
            else -> false
        }
        if (shown && available(action)) open(if (action == PlayerShortcut.EPISODES) episodes() else action.sheet)
    }

    companion object {
        const val LIMIT = 3
        private const val PREFIX = "v1:"
        val Default = PlayerControlLayout(listOf(PlayerShortcut.SOURCES, PlayerShortcut.AUDIO, PlayerShortcut.SUBTITLES))

        fun decode(value: String?): PlayerControlLayout {
            if (value == null || value.length > 512 || !value.startsWith(PREFIX)) return Default
            if (value == PREFIX) return PlayerControlLayout(emptyList())
            val pins = value.removePrefix(PREFIX).split(',').mapNotNull { id ->
                PlayerShortcut.entries.find { it.id == id }
            }.distinct().take(LIMIT)
            return if (pins.isEmpty()) Default else PlayerControlLayout(pins)
        }
    }
}
