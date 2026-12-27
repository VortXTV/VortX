package com.vortx.android.catalog

import org.json.JSONArray

/** The bundled film-only index is shared with Apple and web. Never match on names. */
class FilmWatchOrders internal constructor(raw: String) {
    data class Film(val imdb: String, val tmdb: Int, val title: String, val year: Int, val story: Int) {
        val aliases = listOf(imdb, "tmdb:$tmdb", "tmdb:movie:$tmdb")
        // The watched index has no media types. Bare TMDB film and series IDs overlap.
        val watchIds = listOf(imdb, "tmdb:movie:$tmdb")
        val poster get() = "https://images.metahub.space/poster/medium/$imdb/img"
    }

    data class Match(
        val name: String,
        val current: Film,
        private val films: List<Film>,
        val completed: Set<String> = emptySet(),
    ) {
        fun forRoute(route: String) = takeIf {
            !(route.startsWith("tt") || route.startsWith("tmdb:")) || route in current.aliases
        }
        val aliases get() = films.flatMapTo(hashSetOf()) { it.aliases }

        fun films(release: Boolean) = if (release) films else films.sortedBy { it.story }
        fun watched(ids: Set<String>) = films.count { it.watchIds.any(ids::contains) }
    }

    private val index = buildMap<String, Match> {
        val guides = JSONArray(raw)
        val imdb = Regex("tt[0-9]{5,12}")
        repeat(guides.length()) { group ->
            val guide = guides.getJSONObject(group)
            val name = guide.getString("name")
            val rows = guide.getJSONArray("films")
            val films = List(rows.length()) { i ->
                val film = rows.getJSONObject(i)
                Film(film.getString("imdb"), film.getInt("tmdb"), film.getString("title"),
                    film.getInt("year"), film.getInt("story"))
            }
            require(name.isNotBlank() && films.size > 1 && films.map { it.story }.sorted() == (1..films.size).toList())
            for (film in films) {
                require(film.title.isNotBlank() && film.tmdb > 0 && imdb.matches(film.imdb))
                val match = Match(name, film, films)
                for (id in film.aliases) require(put(id, match) == null)
            }
        }
    }

    // Look up only the films in this title's guide. Never infer completion from saved or partial plays.
    internal fun completed(id: String, count: (String) -> Int): Match? = index[id]?.let { guide ->
        val done = guide.films(true).filter { film -> film.watchIds.any { count(it) > 0 } }
        guide.copy(completed = done.mapTo(hashSetOf()) { it.imdb })
    }

    fun match(ids: List<String>): Match? {
        var result: Match? = null
        for (id in ids) {
            if (!id.startsWith("tt") && !id.startsWith("tmdb:")) continue
            val next = index[id] ?: return null
            if (result != null && result.current != next.current) return null
            result = next
        }
        return result
    }
}
