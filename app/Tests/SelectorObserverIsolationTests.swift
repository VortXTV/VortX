// Selector observers on main-actor controllers, reached from a background thread. NotificationCenter calls a
// selector observer synchronously on the posting thread. AVPlayerItem documents that its notifications may come
// on another thread than the one that registered, and the system posts AVAudioSession's route changes on a
// secondary thread. A selector method of a @MainActor class (AVPlayerEngineController; MPVMetalViewController
// through UIViewController) is main-actor isolated, and its @objc thunk checks the executor and traps before the
// method body runs. A Selector carries no isolation, so the compiler never warns.
//
// The runner splices each production selector DECLARATION (its attributes, modifiers and signature, as shipped)
// in place of the PRODUCTION_DECLARATIONS marker, each with a probe body, into a @MainActor class like the ones
// that declare them. It runs one selector per process, since a trap ends the process. Whether the handling then
// reaches the main actor is SelectorObserverDeliveryTests. No app, player, AVFoundation playback or saved data.
// Run from repository root: bash scripts/test-offmain-notification-isolation.sh

import Foundation

/// The selectors that ran, in order. Written from whichever thread NotificationCenter called them on.
final class SelectorProbe: @unchecked Sendable {
    static let calls = SelectorProbe()
    private let lock = NSLock()
    private var names: [String] = []
    func record(_ name: String) { lock.withLock { names.append(name) } }
    var all: [String] { lock.withLock { names } }
}

@MainActor final class SelectorDeclarations: NSObject {
    // PRODUCTION_DECLARATIONS

    /// Observes `name`'s selector under a notification name of this check's own; nil for an unknown selector.
    func observe(_ name: String) -> Notification.Name? {
        let selector: Selector
        switch name {
        case "didPlayToEnd": selector = #selector(didPlayToEnd(_:))
        case "failedToEnd": selector = #selector(failedToEnd(_:))
        case "mediaSelectionDidChange": selector = #selector(mediaSelectionDidChange(_:))
        case "audioRouteChanged": selector = #selector(audioRouteChanged(_:))
        default: return nil
        }
        let note = Notification.Name("offmain-notification-isolation." + name)
        NotificationCenter.default.addObserver(self, selector: selector, name: note, object: nil)
        return note
    }
}

@main @MainActor
private enum SelectorObserverIsolationTests {
    static func main() async {
        let arguments = ProcessInfo.processInfo.arguments
        let name = arguments.count > 1 ? arguments[1] : ""
        let declarations = SelectorDeclarations()
        guard let note = declarations.observe(name) else {
            print("FAIL: no selector named \(name)")
            exit(2)
        }
        let postedOffMain = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { () -> Void in
                NotificationCenter.default.post(name: note, object: nil)
                done.resume(returning: pthread_main_np() == 0)
            }
        }
        NotificationCenter.default.removeObserver(declarations)
        guard postedOffMain, SelectorProbe.calls.all == [name] else {
            print("FAIL: the \(name) declaration takes a post from a background thread (calls: \(SelectorProbe.calls.all))")
            exit(1)
        }
        print("PASS: the \(name) declaration takes a post from a background thread without trapping")
    }
}
