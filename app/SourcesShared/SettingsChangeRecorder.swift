import SwiftUI

/// Records preference writes on the `[settings]` channel (`SettingsChangeLog`) only while the Settings screen it
/// wraps is on view, using the same visibility as `VisibleCore`. One modifier on each platform's Settings root.
struct SettingsChangeRecorder: ViewModifier {
    @Environment(\.engineObservationActive) private var visible
    @State private var pendingLogTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .task(id: visible) {
                if !visible {
                    pendingLogTask?.cancel()
                    pendingLogTask = nil
                }
                SettingsChangeLog.setWatching(visible)   // on appear and on every visibility change
            }
            .onDisappear {
                pendingLogTask?.cancel()
                pendingLogTask = nil
                SettingsChangeLog.setWatching(false)
            }
            // Defaults are written off main too (the usenet memory's save queue, RemoteConfig, trickplay lookups),
            // and UserDefaults posts on the writing thread. This action is main-actor isolated: hop first.
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .receive(on: DispatchQueue.main)) { _ in
                guard visible else { return }
                // A single settings/profile operation can write several defaults. Wait for that burst to
                // settle so one main-thread snapshot/diff replaces one pass per notification.
                pendingLogTask?.cancel()
                pendingLogTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(75))
                    guard !Task.isCancelled, visible else { return }
                    pendingLogTask = nil
                    SettingsChangeLog.logChanges()
                }
            }
    }
}
