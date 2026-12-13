import Foundation

/// Where Remember filters keeps its setting and the chips it remembers. Apart from `SourceQuickFilterMemory`,
/// which reads the source list types, so the account boundary (`DevicePlaybackMemory`) can name the saved chips
/// on its own. Android keeps the same key names in its SourceQuickFilterMemory.kt.
enum SourceQuickFilterMemoryKeys {
    /// The Remember filters setting. It is how this device works, so it stays when the account changes.
    static let enabled = "vortx.streams.rememberQuickFilters"
    /// One saved value per profile: `<savedPrefix><profile id>`.
    static let savedPrefix = "vortx.streams.savedQuickFilters."
}
