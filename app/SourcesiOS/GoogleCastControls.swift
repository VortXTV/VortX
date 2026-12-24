#if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
import SwiftUI

import UIKit
@preconcurrency import GoogleCast

/// Use Google's supplied Cast button at the top level. Its normal SDK action presents discovery,
/// network permission and the device/control dialog. The additional target captures explicit media
/// intent; it never exports a URL merely because the button is mounted or discovery resumes.
struct GoogleCastActionButton: UIViewRepresentable {
    let enabled: Bool
    let action: () -> Void
    @MainActor final class Coordinator: NSObject {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
        @objc func tapped() { action() }
    }
    func makeCoordinator() -> Coordinator { Coordinator(action: action) }
    func makeUIView(context: Context) -> GCKUICastButton {
        let button = GCKUICastButton(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        button.tintColor = .white
        button.accessibilityLabel = "Google Cast"
        button.addTarget(context.coordinator, action: #selector(Coordinator.tapped), for: .touchUpInside)
        button.isEnabled = enabled
        return button
    }
    func updateUIView(_ button: GCKUICastButton, context: Context) {
        context.coordinator.action = action
        button.isEnabled = enabled
    }
}

struct GoogleCastPlaybackOverlay: View {
    @ObservedObject var manager: GoogleCastManager
    let close: () -> Void
    let chooseSource: (() -> Void)?
    @State private var seekTarget = 0.0
    @State private var scrubbing = false
    var body: some View {
        if let approval = manager.state.approval {
            ZStack {
                VortXModalShield().ignoresSafeArea()
                ViewThatFits(in: .vertical) {
                    prompt(approval)
                    ScrollView { prompt(approval) }
                }
                .padding(16)
            }
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape) { manager.cancelLoad(approval) }
        } else if manager.state.owned {
            ScrollView {
            VStack(spacing: 24) {
                HStack {
                    Button("Close player", action: close).padding(.horizontal, 10).frame(minHeight: 44)
                        .vortxGlassControl(in: Capsule())
                    Spacer()
                    GoogleCastActionButton(enabled: true, action: {}).frame(width: 44, height: 44)
                        .vortxGlassControl(in: Circle())
                    Button("Stop casting") { manager.stopCasting() }.padding(.horizontal, 10).frame(minHeight: 44)
                        .vortxGlassControl(in: Capsule())
                }
                Spacer()
                Image(systemName: "tv.and.wifisignal").font(.system(size: 52))
                Text("Casting to \(manager.state.device)").font(.title2)
                if manager.state.suspended {
                    Text("Reconnecting to receiver…").font(.body)
                } else {
                    HStack(spacing: 32) {
                        Button { manager.seek(by: -10) } label: {
                            Image(systemName: "gobackward.10").font(.largeTitle).frame(width: 60, height: 60)
                                .vortxGlassControl(in: Circle())
                        }.accessibilityLabel("Skip back 10 seconds")
                        Button { manager.togglePause() } label: {
                            Image(systemName: manager.state.paused ? "play.fill" : "pause.fill")
                                .font(.largeTitle).frame(width: 60, height: 60)
                                .vortxGlassControl(in: Circle())
                        }.accessibilityLabel(manager.state.paused ? "Play" : "Pause")
                        Button { manager.seek(by: 10) } label: {
                            Image(systemName: "goforward.10").font(.largeTitle).frame(width: 60, height: 60)
                                .vortxGlassControl(in: Circle())
                        }.accessibilityLabel("Skip forward 10 seconds")
                    }
                    if !manager.state.videoReported {
                        Text("The receiver hasn’t reported a video size. If you hear sound without a picture, try an SDR MP4 with H.264 video and AAC audio.")
                            .font(.callout).multilineTextAlignment(.center).frame(maxWidth: 440)
                    }
                    if let chooseSource {
                        Button("Stop casting and choose another source", action: chooseSource)
                            .padding(.horizontal, 16).frame(minHeight: 44).vortxGlassControl(in: Capsule())
                    }
                    switch manager.state.caption {
                    case .off:
                        EmptyView()
                    case .unavailable:
                        Text("The receiver hasn’t confirmed these captions. Choose a subtitle track there if available.")
                    case .active:
                        Text("Matching captions are on.")
                    case .offer(let owner, let ids):
                        Button(manager.state.choosingCaption ? "Checking captions…" : "Use matching captions") {
                            manager.useSelectedCaption(.offer(owner: owner, ids: ids))
                        }
                        .disabled(manager.state.choosingCaption)
                        .padding(.horizontal, 16).frame(minHeight: 44)
                        .vortxGlassControl(in: Capsule())
                    }
                    if manager.state.duration > 0 {
                        Slider(value: Binding(get: { scrubbing ? seekTarget : manager.state.position }, set: { seekTarget = $0 }),
                               in: 0...max(1, manager.state.duration), onEditingChanged: { editing in
                            if editing { seekTarget = manager.state.position }
                            scrubbing = editing
                            if !editing { manager.seek(to: seekTarget) }
                        }).accessibilityLabel("Receiver playback position")
                    }
                }
                Text("\(Int(min(604800, max(0, manager.state.position.isFinite ? manager.state.position : 0)))) / \(Int(min(604800, max(0, manager.state.duration.isFinite ? manager.state.duration : 0)))) seconds")
                    .monospacedDigit().accessibilityLabel("Receiver progress")
                Spacer()
            }
            .padding(24).frame(maxWidth: .infinity, minHeight: 280)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.Palette.canvas).foregroundStyle(Theme.Palette.textPrimary)
            .buttonStyle(.plain)
        }
    }

    private func prompt(_ approval: GoogleCastLoadApproval) -> some View {
        VStack(spacing: 16) {
            Text("Cast to \(manager.state.device)?").font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Text("The receiver will fetch this video and use its own audio settings. Closing the player ends casting.")
            if manager.state.needsHDRSupport {
                Text("This video needs a receiver and display that support its HDR format. If the picture is missing, try an SDR source.")
                    .font(.callout.weight(.medium))
            }
            if manager.state.phoneHosted {
                Text("Keep VortX open on this device. This video stops if VortX goes into the background.")
                    .font(.callout.weight(.medium))
            }
            if approval.preview != nil {
                Text("You can also send the address of the public WebVTT file you previewed. The receiver downloads that file separately.")
                Button {
                    manager.confirmLoad(approval, sharing: true)
                } label: {
                    promptLabel(manager.state.verifyingPreview ? "Checking subtitles…" : "Send video and public subtitles")
                }
                .disabled(manager.state.verifyingPreview)
            }
            Button {
                manager.confirmLoad(approval, sharing: false)
            } label: {
                promptLabel(approval.preview == nil ? "Send video" : "Send video only", active: true)
            }
            .disabled(manager.state.verifyingPreview)
            Button(role: .cancel) { manager.cancelLoad(approval) } label: { promptLabel("Cancel") }
        }
        .padding(24).frame(maxWidth: 440)
        .multilineTextAlignment(.center)
        .vortxGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous),
                    fillAlpha: VortXGlass.cardFillAlpha, shadow: .card)
        .foregroundStyle(Theme.Palette.textPrimary)
        .buttonStyle(.plain)
    }

    private func promptLabel(_ title: LocalizedStringKey, active: Bool = false) -> some View {
        Text(title).font(.headline)
            .foregroundStyle(active ? Theme.Palette.onAccent : Theme.Palette.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44)
            .vortxGlassControl(in: Capsule(), active: active)
    }
}
#endif
