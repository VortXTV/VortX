#if !CINEMA_UI_SMOKE_RENDERER
import AVFoundation
import SwiftUI

/// The selected row and column can grow without tearing down or retuning
/// decoders. Two panes stack on a phone in portrait.
enum LiveMultiviewLayout {
    static func frames(size: CGSize, count: Int, selected: Int, large: Bool) -> [CGRect] {
        let columns = count == 2 && size.height > size.width ? 1 : 2
        let rows = count / columns
        let gap: CGFloat = 8
        func dimension(_ extent: CGFloat, parts: Int, first: Bool, chosen: Bool) -> (CGFloat, CGFloat) {
            if parts == 1 { return (0, extent) }
            let available = max(0, extent - gap)
            let fraction: CGFloat = !large ? 0.5 : (chosen ? 0.62 : 0.38)
            let cut = (available * fraction).rounded(.down)
            return first ? (0, cut) : (cut + gap, available - cut)
        }
        return (0..<count).map { index in
            let x = dimension(size.width, parts: columns, first: index % columns == 0, chosen: selected % columns == 0)
            let y = dimension(size.height, parts: rows, first: index / columns == 0, chosen: selected / columns == 0)
            return CGRect(x: x.0, y: y.0, width: x.1, height: y.1)
        }
    }
}

extension LiveMultiviewSession.Problem {
    var message: String {
        switch self {
        case .unsupported: return String(localized: "This channel needs the regular player. Multiview supports clear live HLS only.")
        case .unavailable: return String(localized: "Playback stopped. Check your connection or try fewer streams.")
        case .duplicate: return String(localized: "This channel is already in Multiview.")
        case .busy: return String(localized: "Close other playback or recording before starting Multiview.")
        case .capacity: return String(localized: "Stream limit reached. Check your allowance or remove a channel.")
        case .pending: return String(localized: "Wait for the current channel check to finish.")
        case .occupied: return String(localized: "Remove channels from panes 3 and 4 before switching to two panes.")
        }
    }
}

struct LiveMultiviewGrid: View {
    @ObservedObject var session: LiveMultiviewSession
    let choices: LiveMultiviewChoices
    let large: Bool
    let choose: (Int) -> Void
    @FocusState private var focus: Int?
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        GeometryReader { geometry in
            let frames = LiveMultiviewLayout.frames(size: geometry.size, count: session.count,
                                                     selected: session.selected, large: large)
            let visible = session.expanded ? [session.selected] : Array(frames.indices)
            ForEach(visible, id: \.self) { index in
                let frame = session.expanded ? CGRect(origin: .zero, size: geometry.size) : frames[index]
                tile(index)
                    .frame(width: frame.width, height: frame.height)
                    .position(x: direction == .rightToLeft ? geometry.size.width - frame.midX : frame.midX,
                              y: frame.midY)
            }
        }
        .onAppear { focus = session.selected }
        .onValueChange(of: session.expanded) { _ in focus = session.selected }
        .onValueChange(of: session.count) { _ in focus = session.selected }
    }

    private func tile(_ index: Int) -> some View {
        let pane = session.panes[index]
        let selected = session.selected == index
        let active = selected && !session.muted && pane?.status == .playing
        let title = pane.flatMap { choices.byID[$0.channel]?.title } ?? String(localized: "Add channel")
        let caption = status(pane?.status, active: active)
        let number = String(localized: "Pane \(index + 1)")
        return Button {
            guard session.valid else { return }
            if pane == nil { choose(index) }
            else if session.expanded { session.toggleExpanded() }
            else { session.select(index) }
        } label: {
            ZStack(alignment: .bottomLeading) {
                Color.black
                if let player = session.output(at: index) as? LiveMultiviewPlayer {
                    LiveMultiviewSurface(player: player.player)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                } else if pane == nil {
                    Image(systemName: "plus.circle").font(.title)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        if pane != nil {
                            Image(systemName: active ? "speaker.wave.2.fill" : "speaker.slash.fill")
                                .accessibilityHidden(true)
                        }
                        Text(verbatim: title).font(Theme.Typography.cardTitle).lineLimit(1)
                    }
                    if !caption.isEmpty { Text(verbatim: caption).font(Theme.Typography.label).lineLimit(2) }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.82))
            }
            .foregroundStyle(.white)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.control)
                    .strokeBorder(selected ? Theme.Palette.accent : Color.white.opacity(0.45), lineWidth: selected ? 4 : 1)
                if focus == index {
                    RoundedRectangle(cornerRadius: Theme.Radius.control).inset(by: 5)
                        .strokeBorder(.white, lineWidth: 2)
                }
            }
            .contentShape(Rectangle())
        }
        .vortxSelfFocusButton()
        .focused($focus, equals: index)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(number), \(title)"))
        .accessibilityValue(Text(verbatim: caption))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(pane == nil ? Text("Choose a live channel.") :
            (session.expanded ? Text("Return to the grid.") : Text("Select this pane for audio and controls.")))
        .accessibilityIdentifier("live.multiview.pane.\(index)")
    }

    private func status(_ status: LiveMultiviewSession.Status?, active: Bool) -> String {
        switch status {
        case nil: return ""
        case .resolving: return String(localized: "Checking channel…")
        case .loading: return String(localized: "Connecting…")
        case .playing: return active ? String(localized: "Live · Sound on") : String(localized: "Live · Muted")
        case .buffering: return String(localized: "Buffering…")
        case .failed(let problem): return problem.message
        }
    }
}

#if os(macOS)
private struct LiveMultiviewSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.layer = AVPlayerLayer(player: player)
        view.wantsLayer = true
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { (view.layer as? AVPlayerLayer)?.player = player }
    static func dismantleNSView(_ view: NSView, coordinator: ()) { (view.layer as? AVPlayerLayer)?.player = nil }
}
#else
private struct LiveMultiviewSurface: UIViewRepresentable {
    let player: AVPlayer
    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
    }
    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ view: Surface, context: Context) { (view.layer as? AVPlayerLayer)?.player = player }
    static func dismantleUIView(_ view: Surface, coordinator: ()) { (view.layer as? AVPlayerLayer)?.player = nil }
}
#endif
#endif
