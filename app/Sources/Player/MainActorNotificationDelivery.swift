import Foundation

/// Hands a note that a selector observer on a main-actor object received to the main actor.
///
/// NotificationCenter calls a selector observer synchronously on the posting thread. A selector method of a
/// @MainActor class is main-actor isolated, so its @objc thunk checks the executor and traps when the post comes
/// from another thread, before the method body runs; a Selector carries no isolation, so the compiler never warns.
/// Such an observer is declared `nonisolated` and passes the note here. On the main thread the handler runs at
/// once, so the order of a main-thread post is unchanged; from any other thread it runs on the main queue.
/// scripts/test-offmain-notification-isolation.sh checks the entries that use it.
enum MainActorNotificationDelivery {
    static func deliver(_ note: Notification, to handler: @escaping @MainActor @Sendable (Notification) -> Void) {
        let delivery = Delivery(note: note, handler: handler)
        if Thread.isMainThread {
            MainActor.assumeIsolated { () -> Void in delivery.run() }
        } else {
            DispatchQueue.main.async { () -> Void in
                MainActor.assumeIsolated { () -> Void in delivery.run() }
            }
        }
    }

    /// Notification is not Sendable because its object and user info are untyped. The note crosses to main as
    /// posted and is read only there, by the handler; this hand-off never reads or changes it.
    private struct Delivery: @unchecked Sendable {
        let note: Notification
        let handler: @MainActor @Sendable (Notification) -> Void

        @MainActor func run() { handler(note) }
    }
}
