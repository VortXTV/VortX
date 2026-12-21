package com.vortx.android.integrations

internal object TraktSyncSupport {
    fun headers(token: String): Map<String, String> = mapOf(
        "Content-Type" to "application/json",
        "trakt-api-version" to "2",
        "trakt-api-key" to com.vortx.android.BuildConfig.TRAKT_CLIENT_ID.trim(),
        "Authorization" to "Bearer $token",
    )
}
