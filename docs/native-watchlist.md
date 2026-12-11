# Native Watchlist host registers

This is the Watchlist storage format that the Apple and Android apps share. It is
implemented in `app/SourcesShared/VortxNativeWatchlist.swift` and
`android/app/src/main/kotlin/com/vortx/android/library/NativeWatchlistCodec.kt`, and
`test/native-watchlist-canonical.mjs` pins it.

Watchlist is a separate want-to-watch ledger, never an engine-library mutation. Host schema 1
stores each item at `profiles[UUID].fields["watchlist.<type>.<id>"]`, where type is `movie` or
`series` and id is canonical unpadded base64url of the UTF-8 catalog id. A live register value is
`{id,type,name?,poster?,addedAt}` with finite nonnegative epoch **seconds**; null is an explicit
retained removal. The normal host Lamport clock/actor comparison applies independently per item.
Local additions at 1,000 live entries refuse without evicting older entries. Larger peer unions
remain visible and removals remain possible; tombstones are not pruned to satisfy a display cap.

Only an authenticated account's profile-qualified legacy settings array seeds missing registers,
at clock 0 with an immutable content-derived actor, inside the accepted candidate after merging remote host state.
Existing live registers and tombstones always win over that old array. Unqualified local arrays,
unknown-profile or malformed old arrays, and unknown dirty settings remain preserved and visibly
unsynchronized. They neither acquire a fabricated account attribution nor block unrelated supported
settings; successful uploads clear only dirty keys actually represented by the native export.

The acknowledged Watchlist API requires `PlaybackMutationTarget` captured synchronously at the
gesture, before any Task is scheduled. Legacy synchronous mutators cannot bypass native admission.
The Apple `vortx.quickViewEnabled` and Android `vortx.cinema.quickView` Boolean preferences retain
their separate names and defaults; accepting both does not synthesize an alias edit or clock.

The baseline actor is the first 32 hexadecimal characters of SHA-256 over the shared
JavaScript-canonical JSON object `{domain:"vortx-watchlist-baseline-v1",profileId,field,value}`,
formatted as lowercase UUID `8-4-4-4-12` without changing version bits. `profileId` is uppercase
canonical UUID; `field` is the canonical per-item key. The value omits missing/null optional name
and poster and preserves Unicode and finite binary64 seconds through the canonicalizer. Differing
unversioned authenticated baselines therefore converge as distinct immutable clock-0 events, while
any explicit native add/removal at clock 1 or higher dominates both. No deployed zero-actor carrier
is migrated or re-clocked by this rule.
