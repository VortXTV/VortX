import SwiftUI
#if os(macOS)
import IOKit.ps
#elseif os(iOS)
import UIKit
#endif

private enum BrowseRenderingKey: EnvironmentKey {
    static let defaultValue = BrowseRendering(lightweight: false)
}

private enum BrowseDecorationsKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var browseRendering: BrowseRendering {
        get { self[BrowseRenderingKey.self] }
        set { self[BrowseRenderingKey.self] = newValue }
    }

    var browseDecorations: Bool {
        get { self[BrowseDecorationsKey.self] }
        set { self[BrowseDecorationsKey.self] = newValue }
    }
}

/// One battery observer for the app, never a timer or a per-cell subscription.
@MainActor private final class BrowsePower: ObservableObject {
    static let shared = BrowsePower()
    @Published private(set) var saving = false

    private init() {
        #if os(macOS)
        if let source = IOPSNotificationCreateRunLoopSource({ _ in
            Task { @MainActor in BrowsePower.shared.refresh() }
        }, nil)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        #elseif os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        #endif
        refresh()
    }

    func refresh() {
        #if os(macOS)
        let battery = IOPSGetProvidingPowerSourceType(nil)?.takeUnretainedValue() as String? == kIOPSBatteryPowerValue
        #elseif os(iOS)
        let battery = UIDevice.current.batteryState == .unplugged
        #else
        let battery = false
        #endif
        let next = battery || ProcessInfo.processInfo.isLowPowerModeEnabled
        if saving != next { saving = next }
    }
}

struct BrowseAppearanceRoot: ViewModifier {
    @AppStorage(BrowseRendering.lightKey) private var lightweight = false
    @AppStorage(BrowseRendering.ambientKey) private var ambient = "auto"
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @ObservedObject private var power = BrowsePower.shared

    func body(content: Content) -> some View {
        let mode = BrowseRendering(lightweight: lightweight)
        let decorated = mode.decorates(choice: ambient, savingPower: power.saving,
                                       accessible: reduceTransparency || contrast == .increased)
        content
            .modifier(SimpleViewHost(effects: !lightweight && ambient != "off"))
            .environment(\.browseRendering, mode)
            .environment(\.browseDecorations, decorated)
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
                .receive(on: DispatchQueue.main)) { _ in power.refresh() }
            #if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)
                .receive(on: DispatchQueue.main)) { _ in power.refresh() }
            #endif
    }
}
