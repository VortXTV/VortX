import Foundation
// Typecheck stand-in for the one app object the shared indexer editor calls besides the indexer files.
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    func nzbIndexerConfigurationDidChange() {}
}
