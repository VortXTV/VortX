import Combine
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Focus is local only. An installed add-on's declaration cannot promise that
/// a remote stream lookup would be read-only. Only Detail dispatches requests.
@MainActor
final class SourceFocus {
    static let shared = SourceFocus()
    static let keyPrefix = "vortx.streams.focusLookup.v1."

    private let slot = FocusedSourceLookup()
    private var task: Task<Void, Never>?
    private var observations: Set<AnyCancellable> = []
    private var direction: ContinuousClock.Instant?

    /// Use actual directional input, never the first responder assigned on launch.
    func directionMoved() {
        clear()
        direction = .now
    }

    private var mayPrepare: Bool {
        let process = ProcessInfo.processInfo
        guard !process.isLowPowerModeEnabled, process.thermalState == .nominal || process.thermalState == .fair,
              !PerformanceMode.reduced, !FullscreenPlaybackGate.shared.playerActive,
              ConnectivityMonitor.shared.permitsSourceFocus else { return false }
        #if os(macOS)
        return NSApp.isActive && NSApp.keyWindow?.occlusionState.contains(.visible) == true
        #else
        return UIApplication.shared.applicationState == .active
        #endif
    }

    enum Interest { case navigation, preview, pointer }

    @discardableResult
    func begin(_ interest: Interest, type: String, id: String, videoID: String? = nil) -> UUID? {
        if interest == .navigation {
            guard let direction, ContinuousClock.now - direction < .milliseconds(250) else { return nil }
            self.direction = nil
        }
        #if os(macOS)
        // Scrolling under a stationary cursor can also send a hover event.
        if interest == .pointer, NSApp.currentEvent?.type != .mouseMoved { return nil }
        #endif
        guard let target = FocusedSourceLookup.Target(type: type, id: id, videoID: videoID),
              let visit = ProfileStore.shared.editableBadgeVisit,
              UserDefaults.standard.bool(forKey: Self.keyPrefix + visit.viewer.key), mayPrepare else { return nil }
        if interest == .preview, let transferred = slot.transfer(target) { return transferred }
        let core = CoreBridge.shared
        guard let navigation = core.captureNativeAcceptedNavigationTarget() else { return nil }
        clear()
        let prefs = SourcePreferences.shared
        let signature = prefs.rankingSignature.hashValue
        guard let ticket = slot.begin(target, isCurrent: { [weak self] in
            self?.mayPrepare == true && ProfileStore.shared.editableBadgeVisit == visit &&
                UserDefaults.standard.bool(forKey: Self.keyPrefix + visit.viewer.key) &&
                prefs.rankingSignature.hashValue == signature && core.nativeAcceptedNavigationTargetIsCurrent(navigation)
        }) else { return nil }
        prefs.objectWillChange.sink { [weak self] _ in self?.clear() }.store(in: &observations)
        ProfileStore.shared.$activeID.removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.clear() }.store(in: &observations)
        ProfileStore.shared.$pickedThisLaunch.dropFirst().filter { !$0 }
            .sink { [weak self] _ in self?.clear() }.store(in: &observations)
        FullscreenPlaybackGate.shared.$activePlayers.dropFirst().filter { $0 > 0 }
            .sink { [weak self] _ in self?.clear() }.store(in: &observations)
        #if os(macOS)
        let leave = [NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification,
                     NSScrollView.willStartLiveScrollNotification]
        #else
        let leave = [UIApplication.willResignActiveNotification, UIApplication.didReceiveMemoryWarningNotification]
        #endif
        for notice in leave + [VortXSyncManager.credentialScopeDidChangeNote, LegacyWatchOwnership.sessionDidChange] {
            NotificationCenter.default.publisher(for: notice).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.clear() }.store(in: &observations)
        }
        task = Task { [weak self] in
            do { try await Task.sleep(for: FocusedSourceLookup.dwell) } catch { return }
            guard let self, !Task.isCancelled, slot.ticket == ticket else { return }
            let started = ContinuousClock.now
            slot.settle(ticket) { target in
                core.lookupInstalledSources(target, navigation: navigation)
            }
            guard slot.ticket == ticket else {
                if slot.ticket == nil { clear() }
                return
            }
            VXProbe.log("sources", "focus lookup local duration=\(ContinuousClock.now - started)")
            await StreamRanking.prepareSourcePatterns()
            do { try await Task.sleep(until: started + FocusedSourceLookup.lifetime, clock: .continuous) }
            catch { return }
            if slot.ticket == ticket { clear() }
        }
        return ticket
    }

    func adopt(type: String, id: String, videoID: String? = nil) {
        guard slot.ticket != nil, let target = FocusedSourceLookup.Target(type: type, id: id, videoID: videoID) else { return }
        slot.adopt(target)
    }

    func leave(_ ticket: UUID?) {
        guard let ticket, slot.observer == ticket else { return }
        slot.leave(ticket)
        if slot.ticket == nil { clear() }
    }

    func clear() {
        direction = nil
        slot.clear()
        task?.cancel()
        task = nil
        observations.removeAll()
    }

    func take(action: VortxJSON, fresh: Bool) -> FocusedSourceLookup.Plan? {
        guard slot.ticket != nil else { return nil }
        defer { clear() }
        let plan = slot.take(action: action, fresh: fresh)
        if plan != nil { VXProbe.log("sources", "focus lookup reused") }
        return plan
    }
}

/// The same settled, unlocked owner and profile as the local source display settings.
/// A binding retained by an old settings page cannot grant a successor permission.
struct FocusedSourceSetting: View {
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var account = VortXSyncManager.shared

    var body: some View {
        if let visit = profiles.editableBadgeVisit {
            Choice(visit: visit).id(visit.viewer.key)
        }
    }

    private struct Choice: View {
        let visit: SourceBadgeVisit
        @AppStorage private var enabled: Bool

        init(visit: SourceBadgeVisit) {
            self.visit = visit
            _enabled = AppStorage(wrappedValue: false, SourceFocus.keyPrefix + visit.viewer.key)
        }

        var body: some View {
            Toggle(isOn: Binding(get: { enabled }, set: { value in
                guard ProfileStore.shared.editableBadgeVisit == visit else { return }
                SourceFocus.shared.clear()
                enabled = value
            })) {
                Text("Look up sources on focus")
                    #if os(tvOS)
                    .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                    #endif
            }
            .toggleStyle(.switch)
            .tint(Theme.Palette.accent)
            #if os(tvOS)
            Text("Pause on a Home poster to check installed add-ons on this Apple TV. Source requests wait until you open the title.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            #elseif os(macOS)
            Text("Pause on a Home poster or in Quick View to check installed add-ons on this Mac. Source requests wait until you open the title.")
                .font(.footnote).foregroundStyle(.secondary)
            #else
            Text("Pause in Quick View to check installed add-ons for a movie on this device. Source requests wait until you open the title.")
                .font(.footnote).foregroundStyle(.secondary)
            #endif
        }
    }
}

private struct SourceFocusVisibleKey: EnvironmentKey {
    static let defaultValue = false
}
extension EnvironmentValues {
    var sourceFocusVisible: Bool {
        get { self[SourceFocusVisibleKey.self] }
        set { self[SourceFocusVisibleKey.self] = newValue }
    }
}
