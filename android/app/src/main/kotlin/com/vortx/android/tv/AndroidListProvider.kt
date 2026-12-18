package com.vortx.android.tv

import android.content.ContentProviderOperation
import android.content.ContentUris
import android.content.Context
import android.database.Cursor
import android.content.Intent
import android.media.tv.TvContract.BaseTvColumns.COLUMN_PACKAGE_NAME
import android.net.Uri
import android.provider.BaseColumns._ID
import androidx.core.graphics.drawable.toBitmap
import androidx.tvprovider.media.tv.ChannelLogoUtils
import androidx.tvprovider.media.tv.PreviewChannel
import androidx.tvprovider.media.tv.PreviewProgram
import android.media.tv.TvContract
import android.media.tv.TvContract.Channels
import android.media.tv.TvContract.PreviewPrograms
import com.vortx.android.model.MediaType
import com.vortx.android.ui.tv.TvActivity

/** A preview channel is independent of the system Play Next table. Never mutate another app's rows. */
internal class AndroidListProvider(private val context: Context) : ListProvider {
    private val resolver = context.contentResolver

    private fun <T> owned(
        uri: Uri, internalID: String, extra: String, vararg details: String, make: (Long, String, Long, Cursor) -> T,
    ): List<T> {
        val columns = arrayOf(_ID, COLUMN_PACKAGE_NAME, internalID, extra, *details)
        return checkNotNull(resolver.query(uri, columns, null, null, null)).use { cursor ->
            val id = cursor.getColumnIndexOrThrow(_ID)
            val packageName = cursor.getColumnIndexOrThrow(COLUMN_PACKAGE_NAME)
            val tag = cursor.getColumnIndexOrThrow(internalID)
            val field = cursor.getColumnIndexOrThrow(extra)
            buildList {
                while (cursor.moveToNext()) {
                    if (cursor.isNull(id) || cursor.getString(packageName) != context.packageName) continue
                    val key = cursor.getString(tag) ?: continue
                    if (key.startsWith(ListGrant.PREFIX)) add(make(cursor.getLong(id), key, cursor.getLong(field), cursor))
                }
            }
        }
    }

    override fun channels() = owned(Channels.CONTENT_URI, Channels.COLUMN_INTERNAL_PROVIDER_ID,
        Channels.COLUMN_BROWSABLE) { id, tag, visible, _ -> ListChannel(id, tag, visible == 1L) }

    override fun programs() = owned(PreviewPrograms.CONTENT_URI, PreviewPrograms.COLUMN_INTERNAL_PROVIDER_ID,
        PreviewPrograms.COLUMN_CHANNEL_ID, PreviewPrograms.COLUMN_TITLE, PreviewPrograms.COLUMN_POSTER_ART_URI,
        PreviewPrograms.COLUMN_WEIGHT) { id, tag, channel, row ->
        ListProgram(id, channel, tag.removePrefix(ListGrant.PREFIX),
            row.getString(row.getColumnIndexOrThrow(PreviewPrograms.COLUMN_TITLE)),
            row.getString(row.getColumnIndexOrThrow(PreviewPrograms.COLUMN_POSTER_ART_URI)),
            row.getInt(row.getColumnIndexOrThrow(PreviewPrograms.COLUMN_WEIGHT)))
    }

    override fun create(tag: String, list: PublicTVList): Long {
        val title = context.getString(list.list.titleResource)
        val tab = if (list.type == MediaType.MOVIE) com.vortx.android.R.string.collections_category_movies
            else com.vortx.android.R.string.collections_category_shows
        val values = PreviewChannel.Builder()
            .setDisplayName("VortX · $title · " + context.getString(tab))
            .setInternalProviderId(tag)
            .setAppLinkIntent(Intent(context, TvActivity::class.java).setAction(Intent.ACTION_MAIN))
            .build().toContentValues()
        val channel = ContentUris.parseId(checkNotNull(resolver.insert(Channels.CONTENT_URI, values)))
        val logo = context.applicationInfo.loadIcon(context.packageManager).toBitmap(128, 128)
        check(ChannelLogoUtils.storeChannelLogo(context, channel, logo))
        return channel
    }

    override fun reconcile(dropChannels: List<Long>, dropPrograms: List<Long>, writes: List<ListCard>) {
        val operations = arrayListOf<ContentProviderOperation>()
        for (id in dropPrograms) operations += ContentProviderOperation.newDelete(TvContract.buildPreviewProgramUri(id)).withExpectedCount(1).build()
        for (id in dropChannels) operations += ContentProviderOperation.newDelete(TvContract.buildChannelUri(id)).withExpectedCount(1).build()
        for (card in writes) {
            val link = Intent(context, TvActivity::class.java).setAction(Intent.ACTION_VIEW)
                .setData(Uri.parse(LINK_PREFIX + card.token))
            val values = PreviewProgram.Builder()
                .setChannelId(card.channel)
                .setInternalProviderId(ListGrant.PREFIX + card.token)
                .setType(if (card.type == MediaType.MOVIE) PreviewPrograms.TYPE_MOVIE else PreviewPrograms.TYPE_TV_SERIES)
                .setTitle(card.title)
                .setPosterArtUri(Uri.parse(card.poster))
                .setPosterArtAspectRatio(PreviewPrograms.ASPECT_RATIO_2_3)
                .setWeight(card.weight)
                .setIntent(link)
                .build().toContentValues()
            val operation = if (card.id < 0) ContentProviderOperation.newInsert(PreviewPrograms.CONTENT_URI)
                else ContentProviderOperation.newUpdate(TvContract.buildPreviewProgramUri(card.id)).withExpectedCount(1)
            operations += operation.withValues(values).build()
        }
        if (operations.isNotEmpty()) resolver.applyBatch(checkNotNull(PreviewPrograms.CONTENT_URI.authority), operations)
    }

    companion object {
        const val LINK_PREFIX = "vortx-preview://open/"
        fun token(intent: Intent?): String? {
            if (intent?.action != Intent.ACTION_VIEW) return null
            val data = intent.dataString ?: return null
            return data.removePrefix(LINK_PREFIX).takeIf { data.startsWith(LINK_PREFIX) && it.matches(Regex("[0-9a-f]{64}")) }
        }
    }
}
