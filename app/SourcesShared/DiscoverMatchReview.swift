import SwiftUI
#if !os(tvOS)
import CoreTransferable
import UniformTypeIdentifiers
#endif

/// Inspect only the current, settled Discover selection. Keep result review
/// opt-in so an ordinary search or page load does no extra eligibility work.
struct DiscoverReviewButton: View {
    @ObservedObject var draws: DiscoverDrawSession
    let page: String?
    let query: DiscoverQuery
    let isActive: Bool
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @State private var review: PickTogetherAccess?
    @State private var unavailable = false

    var body: some View {
        if query.isActive, let owner = feedback.viewer, let page {
            Button {
                guard isActive, feedback.viewer == owner, draws.query == query,
                      page == CoreBridge.shared.discover?.pageGeneration,
                      let visit = PickTogetherAccess(draws: draws), !visit.titles.isEmpty else {
                    unavailable = true
                    return
                }
                review = visit
            } label: { Label("Why & share", systemImage: "square.and.arrow.up") }
            .buttonStyle(ChipButtonStyle())
            .disabled(!isActive)
            .accessibilityHint("Review matching titles and preview public IDs before sharing")
            .alert("No eligible public titles", isPresented: $unavailable) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Try another filter or wait for the current catalogue to finish loading.")
            }
            .sheet(item: $review) { visit in
                let now = Date()
                let cards = visit.titles.prefix(24).compactMap { title -> DiscoverHomePage.Card? in
                    let item = title.meta
                    guard let reason = query.reason(for: item, now: now) else { return nil }
                    return .init(id: item.id, type: item.type, name: item.name, reason: reason)
                }
                DiscoverMatchReview(row: .init(id: UUID(), name: "", cards: cards)) {
                    visit.isCurrent && review === visit && isActive && page == CoreBridge.shared.discover?.pageGeneration
                }
                .onReceive(visit.$retired) { if $0 { review = nil } }
            }
            .onValueChange(of: isActive) { active in if !active { review = nil } }
            .onValueChange(of: self.page) { _ in review = nil }
            .onDisappear { review = nil }
        }
    }
}

#if !os(tvOS)
/// A delayed export must still belong to the preview the viewer approved.
private struct DiscoverIDTransfer: Transferable {
    let approved: @MainActor @Sendable () -> String?
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .utf8PlainText) { item in
            try Task.checkCancellation()
            guard let text = await item.approved() else { throw CancellationError() }
            return Data(text.utf8)
        }
    }
}
#endif

struct DiscoverMatchReview: View {
    let row: DiscoverHomePage.Row
    let current: @MainActor () -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var sharing = false
    #if os(tvOS)
    @State private var qr: CGImage?
    #endif

    var body: some View {
        Group {
            if current() {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    HStack {
                        Text(sharing ? "Share preview" : "Why these titles?").font(Theme.Typography.cardTitle)
                            .accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button("Done") { dismiss() }
                            .buttonStyle(ChipButtonStyle())
                            #if !os(tvOS)
                            .keyboardShortcut(.cancelAction)
                            #endif
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: Theme.Space.sm) {
                            if sharing, let text = row.shareText { sharePreview(text) }
                            else { matches }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(Theme.Space.lg)
                .foregroundStyle(Theme.Palette.textPrimary)
            } else {
                Color.clear.onAppear { dismiss() }
            }
        }
        .vortxDialogSurface()
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 540, minHeight: 360, idealHeight: 640)
        #elseif os(tvOS)
        .onExitCommand { if sharing { sharing = false; qr = nil } else { dismiss() } }
        #endif
    }

    private var matches: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Up to 24 eligible titles in catalogue order.").font(Theme.Typography.label)
            if row.shareText != nil {
                Button { if current() { sharing = true } } label: {
                    Label("Preview public IDs", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(ChipButtonStyle())
            } else {
                Text("No public IMDb IDs to share.").font(Theme.Typography.label)
            }
            ForEach(row.cards, id: \.focusID) { card in
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(verbatim: card.name.addonDisplayText).font(Theme.Typography.cardTitle)
                    Text(verbatim: card.reason).font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                }
                .padding(.vertical, Theme.Space.xs)
                .accessibilityElement(children: .combine)
                #if os(tvOS)
                .focusable()
                #endif
            }
        }
    }

    @ViewBuilder private func sharePreview(_ text: String) -> some View {
        Text("Only the title types and public IMDb IDs below will be shared.").font(Theme.Typography.body)
        Button("Back to matches") {
            sharing = false
            #if os(tvOS)
            qr = nil
            #endif
        }
        .buttonStyle(ChipButtonStyle())
        Text(verbatim: text).font(Theme.Typography.body.monospaced())
            .fixedSize(horizontal: false, vertical: true)
            #if os(tvOS)
            .focusable()
            #endif
        #if os(tvOS)
        Button("Show QR code") { if current() { qr = QRCodeImage.make(text) } }
            .buttonStyle(ChipButtonStyle(selected: true))
        if let qr {
            Image(decorative: qr, scale: 1).interpolation(.none).resizable().scaledToFit()
                .frame(width: 420, height: 420).padding(24).background(.white)
                .accessibilityLabel("Public title IDs QR code")
                .focusable()
        }
        #else
        ShareLink(item: DiscoverIDTransfer(approved: { sharing && current() ? text : nil }),
                  preview: SharePreview("Public title IDs")) {
            Label("Share title IDs", systemImage: "square.and.arrow.up")
        }
        .buttonStyle(ChipButtonStyle(selected: true))
        #endif
    }
}
