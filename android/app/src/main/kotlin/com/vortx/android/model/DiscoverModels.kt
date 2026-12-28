package com.vortx.android.model

/// Discover/Library/Add-ons domain models. These mirror the engine's `Selectable`
/// shapes for `CatalogWithFilters` (Discover) and `LibraryWithFilters` (Library): stremio-core hands
/// back a `request` object alongside every selectable option, which the client is expected to echo
/// straight back (unmodified) to pivot the selection — mirrors Apple `CoreSelectableType`/
/// `CoreSelectableCatalog`/`CoreSelectableExtraOption`'s `request: CoreRequest` fields and
/// `CoreBridge.selectDiscover`/`selectLibrary`. [requestJson] is the exact engine JSON for that option's
/// `request`, kept as an opaque string (never reconstructed field-by-field) so a re-dispatch is
/// byte-for-byte what the engine itself produced — the same contract [EngineActions.loadDiscoverSelect]
/// / [EngineActions.loadLibrarySelect] rely on.

/// One Discover type chip (Movie/Series/Channel/TV/...), engine-driven — NOT the static [MediaType]
/// enum, so an add-on that declares an unusual type still gets a real, working chip.
data class DiscoverTypeOption(val label: String, val selected: Boolean, val requestJson: String)

/// One Discover catalog chip (e.g. "Cinemeta · Popular"), scoped to the currently selected type.
data class DiscoverCatalogOption(val label: String, val selected: Boolean, val requestJson: String)

/// One Discover genre chip, only present when the selected catalog declares a "genre" extra.
data class DiscoverGenreOption(val label: String, val selected: Boolean, val requestJson: String)

/// The full pivot state of one Discover load: every chip row the screen renders, plus whether another
/// page is available (mirrors Apple's `discoverHasNextPage`, simplified to the engine's own cursor).
data class DiscoverFilters(
    val types: List<DiscoverTypeOption> = emptyList(),
    val catalogs: List<DiscoverCatalogOption> = emptyList(),
    val genres: List<DiscoverGenreOption> = emptyList(),
    val hasNextPage: Boolean = false,
    /** A non-null generation also makes a false hasNextPage authoritative. */
    val pageGeneration: java.util.UUID? = null,
)

/// One Library type chip (All/Movie/Series/...).
data class LibraryTypeOption(val label: String, val selected: Boolean, val requestJson: String)

/// One Library sort chip (Recent/A–Z/Most watched/...).
data class LibrarySortOption(val label: String, val selected: Boolean, val requestJson: String)

data class LibraryFilters(
    val types: List<LibraryTypeOption> = emptyList(),
    val sorts: List<LibrarySortOption> = emptyList(),
)

/// One Discover load: the selected catalog's items (already flattened to one row, see
/// [com.vortx.android.engine.EngineState.parseCatalogWithFilters]) alongside the pivot chips to
/// render around it. Bundled into one result so a type/catalog/genre switch is a SINGLE engine
/// round-trip (one `getState` parse), not two.
data class DiscoverResult(
    val items: List<MetaItem> = emptyList(),
    val filters: DiscoverFilters = DiscoverFilters(),
    /** Opaque catalogue key for checking local row visibility without exposing the source URL. */
    @Transient internal val catalogRow: String? = null,
    @Transient internal val owner: com.vortx.android.data.ContinueWatchingOwner? = null,
)

/// One Library load: the filtered/sorted items alongside the pivot chips, same one-round-trip
/// rationale as [DiscoverResult].
data class LibraryResult(
    val items: List<MetaItem> = emptyList(),
    val filters: LibraryFilters = LibraryFilters(),
    /** Read-only presentation scope from the same admitted Library snapshot; never mutation authority. */
    val owner: com.vortx.android.data.ContinueWatchingOwner? = null,
    @Transient internal val finishTimes: FinishTimes<Pair<MediaType, String>>? = null,
)

/// One installed add-on, parsed from `ctx.profile.addons` (mirrors Apple `CoreDescriptor`).
/// [rawDescriptorJson] is the engine's own serialized entry for this add-on, echoed back verbatim on
/// [com.vortx.android.data.CatalogRepository.removeAddon] — `UninstallAddon` takes a full
/// `Descriptor`, so we must hand back exactly what the engine gave us, not a reconstruction.
data class InstalledAddon(
    val transportUrl: String,
    val name: String,
    val logo: String? = null,
    val description: String? = null,
    val isOfficial: Boolean = false,
    val isProtected: Boolean = false,
    val providesStreams: Boolean = false,
    val providesMeta: Boolean = false,
    /// The manifest declares a `subtitles` resource (mirrors Apple `CoreDescriptor.providesSubtitles`,
    /// the `SubtitleAddons.swift:37` union filter): this add-on can be queried for external subtitle
    /// tracks at play time by [com.vortx.android.player.SubtitleAddonService].
    val providesSubtitles: Boolean = false,
    /// The manifest declares at least one catalog (mirrors Apple `CoreDescriptor.hasCatalogs`): drives the
    /// "Catalogs" capability label and nothing else here.
    val hasCatalogs: Boolean = false,
    /// The manifest declares a web configuration page (`behaviorHints.configurable == true`, Apple
    /// `CoreDescriptor.isConfigurable`): the Add-ons row shows a Configure chip that opens
    /// [configureUrl] (browser on phone, QR on TV).
    val isConfigurable: Boolean = false,
    /// Turned OFF for the ACTIVE profile (the per-profile overlay, Apple `Profiles.swift:348
    /// toggleAddon`): still installed account-wide, but excluded from this profile's Home board rows
    /// and stream-source groups. Stamped by the repository from
    /// [com.vortx.android.data.AddonPrefsStore]; the engine itself never sees the flag.
    val isDisabled: Boolean = false,
    val rawDescriptorJson: String,
) {
    override fun toString(): String = "InstalledAddon"

    // Keep personal add-on links out of saved UI keys and focus diagnostics.
    internal val presentationKey: String
        get() = java.security.MessageDigest.getInstance("SHA-256")
            .digest(transportUrl.toByteArray(Charsets.UTF_8)).toHexString()

    /// The transport URL's host, for a short, stable second line under the name (mirrors Apple
    /// `CoreDescriptor.host`).
    val host: String
        get() = runCatching { java.net.URI(transportUrl).host ?: transportUrl }.getOrDefault(transportUrl)

    /// The add-on's configuration page: the manifest URL with the trailing `manifest.json` swapped for
    /// `configure` (the Stremio convention, Apple `CoreDescriptor.configureURL`). Null when the add-on
    /// declares no configuration page. Opens in a browser on phone; the TV Configure sheet shows it as a QR.
    val configureUrl: String?
        get() {
            if (!isConfigurable) return null
            return if (transportUrl.endsWith("/manifest.json")) {
                transportUrl.dropLast("manifest.json".length) + "configure"
            } else {
                transportUrl
            }
        }

    /// "Catalogs · Streams · Metadata · Subtitles", the resource kinds the add-on exposes (Apple
    /// `CoreDescriptor.capabilities`). "Add-on" when it declares none of them.
    val capabilities: String
        get() {
            val caps = buildList {
                if (hasCatalogs) add("Catalogs")
                if (providesStreams) add("Streams")
                if (providesMeta) add("Metadata")
                if (providesSubtitles) add("Subtitles")
            }
            return if (caps.isEmpty()) "Add-on" else caps.joinToString(" · ")
        }
}
