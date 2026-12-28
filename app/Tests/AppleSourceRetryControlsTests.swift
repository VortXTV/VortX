import SwiftUI

/// Control fixtures have no connection or playback implementation.
struct ChipButtonStyle: ButtonStyle {
    var selected = false
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}
enum Theme {
    enum Space { static let sm: CGFloat = 8; static let xs: CGFloat = 4 }
    enum Typography { static let label = Font.caption }
    enum Palette { static let textSecondary = Color.secondary }
}
extension View {
    func onValueChange<T: Equatable>(of _: T, _ action: @escaping (T) -> Void) -> some View { self }
}
@MainActor @propertyWrapper struct VisibleCore: DynamicProperty {
    var wrappedValue: CoreBridge { .shared }
}
@MainActor final class ConnectivityMonitor: ObservableObject {
    static let shared = ConnectivityMonitor()
    var isOffline = false
    var permitsSourceRetry = true
}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    let sourceRetries = SourceRetryQueue()
    struct FailedSource: Identifiable {
        let id: SourceRetryQueue.Key
        let name: String
    }
    func failedSources(title: String, episode: String?) -> [FailedSource] { [] }
    func retrySource(_ key: SourceRetryQueue.Key, title: String, episode: String?, visit: UUID) {}
}
extension VortXSyncManager {
    static let credentialScopeDidChangeNote = Notification.Name("test-only")
}
struct SourceListMockRow { let stream: CoreStream }
struct SourceListMockGroup { let id: String; let addonRows: [SourceListMockRow] }
@MainActor final class SourceListModel: ObservableObject {
    @Published var nzbOrder = NZBDisplayOrder.original
    var quickFilterGroups: [SourceListMockGroup] = []
}
@main @MainActor private enum AppleSourceRetryControlsTests {
    static func main() {
        var failures = 0
        func check(_ ok: Bool, _ label: String) {
            if !ok { failures += 1 }
            print(ok ? "PASS" : "FAIL", label)
        }
        let slot = SourceRetryQueue.Provider.addon(4)
        check(slot.safeName("Example") == "Example", "a safe label remains readable")
        check(slot.safeName("Studio &amp; Co") == "Studio & Co", "a permitted provider name displays once")
        check("The Secret Life of Pets".isPublicProviderCaption && "The Secret Garden".isPublicProviderCaption,
              "the word secret in a film name is not a credential")
        let fallback = slot.safeName("")
        check(!fallback.isEmpty && fallback != SourceRetryQueue.Provider.indexer(4, generation: 0).safeName(""),
              "unsafe labels fall back to a distinct installation type and number")
        for name in ["https://example.invalid/title?key=value", "custom://host", "name\nsecret", "user@example.invalid",
                     "apikey=hidden", "Bearer abc", "private.invalid", "Name (indexer.invalid)", "192.0.2.1",
                     "foo&#64;example&#46;invalid", "P&#97;ssword sample", "Cookie sample", "API key: sample",
                     "secret=demo", "[2001:db8::1]"] {
            check(slot.safeName(name) == fallback, "private provider text cannot enter a retry label")
        }
        check(Set(NZBDisplayOrder.allCases.map(\.label)).count == 5, "each manual mode has a distinct accessible label")
        if failures != 0 { exit(1) }
    }
}
