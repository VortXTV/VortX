import SwiftUI

/// An in-flight press stays on the rail. Back cancels it without pushing a destination.
struct AppleCWProgress: ViewModifier {
    @Environment(\.scenePhase) private var phase
    let pending: Bool
    let cancel: () -> Void

    func body(content: Content) -> some View {
        content
            .onValueChange(of: phase) { if pending && $0 != .active { cancel() } }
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
