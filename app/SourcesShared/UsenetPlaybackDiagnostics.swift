import Foundation

/// Diagnostics lines for an explicit NZB play. Routes are reported as availability only. The NZB link's host
/// (the indexer, as on the indexer search lines) is the only part of the source that enters the log: never its
/// path or query, which carry the API key, and never a provider host or credential.
enum UsenetPlaybackDiagnostics {
    static func routes(_ stream: CoreStream) -> String {
        "savedProviders=\(UsenetProviderStore.isConfigured) addonServers=\(stream.usenetServers.count) "
            + "cloud=\(DebridPlaybackAvailability.shared.canResolveUsenetRemotely) \(indexer(stream))"
    }

    static func outcome(_ result: DebridCoordinator.ExplicitUsenetResolution, stream: CoreStream,
                        startedAt: TimeInterval) -> String {
        let elapsed = String(format: "%.1f", ProcessInfo.processInfo.systemUptime - startedAt)
        switch result {
        case .ready(let ref):
            return "result=ready route=\(ref.usenetRoute?.rawValue ?? "unknown") elapsed=\(elapsed)s \(indexer(stream))"
        case .unsupported: return "result=unsupported elapsed=\(elapsed)s \(indexer(stream))"
        case .failed: return "result=failed elapsed=\(elapsed)s \(indexer(stream))"
        }
    }

    private static func indexer(_ stream: CoreStream) -> String {
        "indexer=\(stream.usenetURLs.first.flatMap(UsenetIndexerRefusals.host(ofNZB:)) ?? "none")"
    }
}
