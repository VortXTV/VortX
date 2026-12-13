import Foundation

/// A ranked link can be retained for the playback decision. A URL, provider label
/// or positive hash lookup does not prove the destination is safe to contact.
struct EpisodePreparationSelection: Sendable {
    let url: URL
    let speculativeURL: URL?

    init?(_ stream: CoreStream) {
        // Check raw hints. isTorrent and isUsenet both hide mixed URL rows.
        guard stream.infoHash == nil, stream.fileIdx == nil, stream.sources == nil,
              stream.nzbUrl == nil, stream.nzbUrls == nil, stream.servers == nil,
              stream.fileMustInclude == nil, stream.ytId == nil, stream.externalUrl == nil,
              !stream.isCommunityJavaScriptProvider,
              let raw = stream.url, let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        self.url = url
        // Every field in CoreStream can come from add-on JSON. No current
        // producer supplies an independent owner-bound, redirect-free grant.
        // Downloaded playback has a separate verified local-file path.
        speculativeURL = nil
    }
}
