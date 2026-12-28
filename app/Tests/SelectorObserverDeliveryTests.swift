// The production selector entries hand their note to the main actor. Each selector observer on a main-actor
// controller is a nonisolated entry, so a post from a background thread does not trap in its @objc thunk (see
// SelectorObserverIsolationTests); the entry then runs the handling on the main actor. AVPlayerEngineController's
// item observers go through MainActorNotificationDelivery: at once when the post comes on the main thread, so
// that order is unchanged, and through the main queue otherwise. MPVMetalViewController's route-change observer
// always goes through the main queue, as it did before.
//
// The runner splices each production entry verbatim in place of the PRODUCTION_ENTRIES marker. The handlers the
// entries call are stand-ins here that record where they ran. No app, player, AVFoundation playback or saved data.
// Run from repository root: bash scripts/test-offmain-notification-isolation.sh

import Foundation

/// Posted as the note's object, to check the note reaches the handler intact.
final class PostedObject: Sendable {}

/// Where each stand-in handler ran. Written from the main thread, read between posts.
final class DeliveryLog: @unchecked Sendable {
    struct Entry: Equatable, Sendable {
        let name: String
        let onMain: Bool
        let object: ObjectIdentifier?
    }

    static let shared = DeliveryLog()
    private let lock = NSLock()
    private var entries: [Entry] = []

    func record(_ name: String, _ note: Notification?) {
        let posted = note?.object as? PostedObject
        let entry = Entry(name: name, onMain: pthread_main_np() != 0, object: posted.map { ObjectIdentifier($0) })
        lock.withLock { entries.append(entry) }
    }

    var count: Int { lock.withLock { entries.count } }

    func take() -> [Entry] {
        lock.withLock {
            let taken = entries
            entries.removeAll()
            return taken
        }
    }
}

@MainActor final class ApplePlaybackLifecycle {
    static let shared = ApplePlaybackLifecycle()
    weak var owner: SelectorEntries?
    func manages(_ player: SelectorEntries) -> Bool { player === owner }
}

/// Stands in for AVPlayerEngineController and MPVMetalViewController: main-actor isolated, with the handlers
/// their entries hand off to.
@MainActor final class SelectorEntries: NSObject {
    nonisolated var startMuted: Bool { false }

    private func handleDidPlayToEnd(_ note: Notification) { DeliveryLog.shared.record("didPlayToEnd", note) }
    private func handleFailedToEnd(_ note: Notification) { DeliveryLog.shared.record("failedToEnd", note) }
    private func handleMediaSelectionDidChange(_ note: Notification) {
        DeliveryLog.shared.record("mediaSelectionDidChange", note)
    }
    private func applyChannelPolicy(force: Bool = false) { DeliveryLog.shared.record("audioRouteChanged", nil) }

    // PRODUCTION_ENTRIES

    /// Observes `name`'s entry under a notification name of this check's own.
    func observe(_ name: String) -> Notification.Name {
        let selector: Selector
        switch name {
        case "didPlayToEnd": selector = #selector(didPlayToEnd(_:))
        case "failedToEnd": selector = #selector(failedToEnd(_:))
        case "mediaSelectionDidChange": selector = #selector(mediaSelectionDidChange(_:))
        default: selector = #selector(audioRouteChanged(_:))
        }
        let note = Notification.Name("offmain-notification-delivery." + name)
        NotificationCenter.default.addObserver(self, selector: selector, name: note, object: nil)
        return note
    }
}

@main @MainActor
private enum SelectorObserverDeliveryTests {
    static var failures = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { print("PASS: \(name)") } else { failures += 1; print("FAIL: \(name)") }
    }

    /// The entries that hand off at once on the main thread (MainActorNotificationDelivery).
    static let immediateOnMain: Set<String> = ["didPlayToEnd", "failedToEnd", "mediaSelectionDidChange"]

    static func main() async {
        let entries = SelectorEntries()
        ApplePlaybackLifecycle.shared.owner = entries
        for name in ["didPlayToEnd", "failedToEnd", "mediaSelectionDidChange", "audioRouteChanged"] {
            let note = entries.observe(name)
            let object = PostedObject()
            // The route-change handler takes no note.
            let expected: ObjectIdentifier? = name == "audioRouteChanged" ? nil : ObjectIdentifier(object)
            let handled = [DeliveryLog.Entry(name: name, onMain: true, object: expected)]

            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async { () -> Void in
                    NotificationCenter.default.post(name: note, object: object)
                    done.resume()
                }
            }
            check(await settled() == handled,
                  "\(name): a post from a background thread is handled once, on the main thread, with its note")

            NotificationCenter.default.post(name: note, object: object)
            if immediateOnMain.contains(name) {
                check(DeliveryLog.shared.count == 1, "\(name): a post on the main thread is handled before it returns")
            }
            check(await settled() == handled, "\(name): a post on the main thread is handled once, on the main thread")
        }
        NotificationCenter.default.removeObserver(entries)
        if failures > 0 {
            print("\(failures) selector delivery check(s) failed")
            exit(1)
        }
        print("Selector delivery checks passed")
    }

    /// Waits up to five seconds for a handler to record, then briefly for any duplicate; returns and clears the log.
    static func settled() async -> [DeliveryLog.Entry] {
        let deadline = Date().addingTimeInterval(5)
        while DeliveryLog.shared.count == 0, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(100))
        return DeliveryLog.shared.take()
    }
}
