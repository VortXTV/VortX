package com.vortx.android.catalog

import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem

/** A guide is a navigation choice. It never enters saved lists or writes watch history. */
internal fun FilmWatchOrders.Match.collection(release: Boolean): CollectionClient.MovieCollection {
    val order = if (release) "Release order" else "Story order"
    return CollectionClient.MovieCollection(
        id = 0,
        name = "$name · $order",
        parts = films(release).map { film ->
            MetaItem(film.imdb, MediaType.MOVIE, film.title, film.poster, film.year.toString(),
                background = "https://images.metahub.space/background/big/${film.imdb}/img",
                watched = film.imdb in completed)
        },
        currentPartId = current.imdb,
    )
}
