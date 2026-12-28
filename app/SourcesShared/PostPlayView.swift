import SwiftUI

struct PostPlaySettings: View {
    @ObservedObject private var feedback = RecommendationFeedback.shared

    var body: some View {
        if let viewer = feedback.viewer {
            Toggle("Show suggestions after playback", isOn: Binding(
                get: { feedback.postPlayEnabled(for: viewer) },
                set: { value in
                    guard feedback.viewer == viewer else { return }
                    PostPlayAccess()?.set(value)
                }))
                .tint(Theme.Palette.accent)
            Text("After the credits of a movie or finished series, suggest titles using this profile’s history on this device. Choose a title to see details.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        }
    }
}

struct CreditSceneBadge: View {
    let hints: Set<SegmentCandidate.Scene>

    static func text(_ hints: Set<SegmentCandidate.Scene>) -> String {
        if hints.contains(.mid), hints.contains(.post) { return String(localized: "Mid- and post-credits scenes") }
        if hints.contains(.mid) { return String(localized: "Mid-credits scene") }
        if hints.contains(.post) { return String(localized: "Post-credits scene") }
        return ""
    }

    var body: some View {
        if !hints.isEmpty {
            Label(Self.text(hints), systemImage: "film")
                .font(Theme.Typography.label).foregroundStyle(.white)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Color.black.opacity(0.84), in: Capsule())
                .accessibilityElement(children: .combine)
                .allowsHitTesting(false)
        }
    }
}

/// Presented by the existing player handoff only after teardown. Choosing a card
/// replaces this page, so Back returns to the screen that launched playback.
struct PostPlayView: View {
    let request: PostPlayRequest
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var queue = PlaybackTitleQueue.shared
    @ObservedObject private var party = WatchPartyLobby.shared
    @State private var selected: PlayerTitleRequest?
    @FocusState private var dismissFocused: Bool

    var body: some View {
        Group {
            if let selected {
                PlayerDestination.title(selected).page
            } else if request.canPresent {
                panel
                    .accessibilityAction(.escape) { dismiss() }
                    #if os(tvOS)
                    .onExitCommand { dismiss() }
                    #endif
                    .onAppear { dismissFocused = true }
                    .onValueChange(of: feedback.revision) { _ in dismiss() }
                    .onValueChange(of: queue.change) { _ in
                        if !request.canPresent { dismiss() }
                    }
                    .onValueChange(of: party.connected) { connected in
                        if connected { dismiss() }
                    }
            } else {
                Color.clear.onAppear { dismiss() }
            }
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(spacing: Theme.Space.md) {
                Text("What to watch next").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button("Done") { dismiss() }
                    .buttonStyle(ChipButtonStyle())
                    .focused($dismissFocused)
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            .padding(.horizontal, Theme.Space.screenInset)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.md) {
                    ForEach(request.picks) { pick in
                        Button {
                            guard selected == nil else { return }
                            guard let destination = request.destination(pick) else { dismiss(); return }
                            selected = destination
                        } label: {
                            card(pick)
                        }
                        .vortxCardButton()
                        .accessibilityElement(children: .combine)
                        .accessibilityHint("Opens title details")
                    }
                }
                .padding(.horizontal, Theme.Space.screenInset)
                .padding(.vertical, Theme.Space.sm)
            }
        }
        .padding(.vertical, Theme.Space.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .foregroundStyle(Theme.Palette.textPrimary)
        .background(Theme.Palette.canvas.ignoresSafeArea())
    }

    #if os(tvOS)
    private let width: CGFloat = 390
    #else
    @ScaledMetric(relativeTo: .headline) private var width: CGFloat = 252
    #endif

    private func card(_ pick: PostPlayPolicy.Pick) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            ZStack {
                Theme.Palette.surface2
                if let raw = pick.title.poster, let url = URL(string: raw), url.scheme == "https",
                   let image = PosterImageLoader.cached(url) ?? PosterImageLoader.cached(url, maxPixel: 600) {
                    #if os(macOS)
                    Image(nsImage: image).resizable().scaledToFill()
                    #else
                    Image(uiImage: image).resizable().scaledToFill()
                    #endif
                } else {
                    Image(systemName: pick.title.type == "movie" ? "film" : "tv")
                        .font(.largeTitle).foregroundStyle(Theme.Palette.textSecondary)
                }
            }
            .frame(width: width, height: width * 0.46).clipped()
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(pick.inOrder ? "Next in collection" : "More like this")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                Text(verbatim: pick.title.name).font(Theme.Typography.cardTitle)
                    .lineLimit(2, reservesSpace: true)
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, Theme.Space.sm)
            .padding(.bottom, Theme.Space.sm)
        }
        .frame(width: width, alignment: .leading)
        .background(Theme.Palette.surface1)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}
