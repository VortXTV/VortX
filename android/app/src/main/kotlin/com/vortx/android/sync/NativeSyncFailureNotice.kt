package com.vortx.android.sync

import com.vortx.android.engine.NativeAccountLimitExceeded
import java.io.IOException
import java.util.concurrent.CancellationException
import org.json.JSONException

/**
 * The engine refused the authenticated account document itself, so the same document cannot open
 * on a retry. It stays an IllegalStateException for every existing caller; the type only lets the
 * sync notice tell a refused document from a lost race without reading an exception message.
 */
internal class NativeAccountDocumentRejected(message: String) : IllegalStateException(message)

/**
 * Decides whether a failed native sync stage is the viewer's business. Every failure is still
 * logged once by its stage and exception class; this only gates the account notice.
 *
 * Routine sync runs race with local edits, account changes and newer requests, and the guards that
 * lose those races raise plain state exceptions. They resolve on the next run, so they stay silent,
 * as do cancellation and connectivity. A notice is for a document this device cannot open: the
 * engine refused it at any stage, or it failed validation while a pulled document was applied.
 */
internal object NativeSyncFailureNotice {
    const val APPLY_STAGE = "account_apply"

    fun isGenuine(stage: String, error: Exception): Boolean = when {
        error is CancellationException || error is IOException -> false
        error is NativeAccountDocumentRejected || error is NativeAccountLimitExceeded -> true
        stage == APPLY_STAGE -> error is IllegalArgumentException || error is JSONException
        else -> false
    }
}
