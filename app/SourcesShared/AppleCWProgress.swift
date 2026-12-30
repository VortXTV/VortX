import SwiftUI

/// An in-flight press stays on the rail. Back cancels it without pushing a destination.
struct AppleCWProgress: ViewModifier {
    @Environment(\.scenePhase) private var phase
    let pending: Bool
    @Binding var unavailable: CWManualSourceRequest?
    let choose: (CWManualSourceRequest) -> Void
    let cancel: () -> Void

    func body(content: Content) -> some View {
        content
            .onValueChange(of: phase) {
                if $0 != .active {
                    unavailable = nil
                    if pending { cancel() }
                }
            }
            .alert("Couldn’t verify a source", isPresented: Binding(
                get: { unavailable != nil }, set: { if !$0 { unavailable = nil } }
            ), presenting: unavailable) { fallback in
                Button("Choose Sources") {
                    let profiles = ProfileStore.shared
                    guard phase == .active, !pending, !profiles.needsPicker,
                          profiles.pickerPresentation().pinChallenge == nil,
                          !FullscreenPlaybackGate.shared.playerActive, fallback.isCurrent else { return }
                    choose(fallback)
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("You can pick a source or try again from Continue Watching.")
            }
            .overlay(alignment: .bottom) {
                if pending {
                    HStack(spacing: Theme.Space.md) {
                        ProgressView()
                        Text("Finding sources…")
                        Button("Cancel", role: .cancel, action: cancel)
                            #if os(macOS)
                            .keyboardShortcut(.cancelAction)
                            #endif
                    }
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
                    .padding()
                    .accessibilityElement(children: .contain)
                }
            }
            #if os(tvOS)
            .onExitCommand(perform: pending ? cancel : nil)
            #endif
    }
}
