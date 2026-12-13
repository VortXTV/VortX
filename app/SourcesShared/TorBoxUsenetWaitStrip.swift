import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - The row a waiting NZB shows

/// Under a usenet source row while the viewer waits for TorBox: what is happening in plain words (stage, percent,
/// time left), a bar while TorBox reports a percent, and the actions that make sense now. Stop waiting keeps the
/// TorBox job; Play now runs the same explicit play again, which finds the job ready. The strip only reads the
/// board, so it never sends anything to TorBox itself. It watches the board on its own, so a list that skips
/// re-rendering unchanged rows still shows each new look.
struct TorBoxUsenetWaitStrip: View {
    let key: String?
    let playNow: () -> Void
    @ObservedObject private var board: TorBoxUsenetWaitBoard

    init(key: String?, board: TorBoxUsenetWaitBoard = .shared, playNow: @escaping () -> Void) {
        self.key = key
        self.playNow = playNow
        _board = ObservedObject(wrappedValue: board)
    }

    var body: some View {
        if let key, let status = board.status(key, owner: TorBoxUsenetWaitBoard.currentOwner()) {
            TorBoxUsenetWaitRowView(row: TorBoxUsenetWaitPresentation.row(status)) { action in
                switch action {
                case .stopWaiting: board.stop(key, owner: TorBoxUsenetWaitBoard.currentOwner())
                case .playNow: playNow()
                case .dismiss: board.clear(key, owner: TorBoxUsenetWaitBoard.currentOwner())
                }
            }
        }
    }
}

private struct TorBoxUsenetWaitRowView: View {
    let row: TorBoxUsenetWaitPresentation.Row
    let act: (TorBoxUsenetWaitPresentation.Action) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
                Image(systemName: symbol)
                    .foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.headline)
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textPrimary)
                    if let detail = row.detail {
                        Text(detail)
                            .font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            // One sentence for VoiceOver, with "percent" said in full. New stages are announced by the page.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(row.spoken)
            .accessibilityAddTraits(row.isWaiting ? .updatesFrequently : [])
            if let fraction = row.fraction {
                ProgressView(value: fraction)
                    .tint(tint)
                    .accessibilityHidden(true)
            }
            HStack(spacing: Theme.Space.sm) {
                // Slots, not actions, carry identity: the button in focus stays in focus when Stop waiting turns
                // into Play now or Dismiss, instead of focus jumping away from the row.
                ForEach(Array(row.actions.enumerated()), id: \.offset) { _, action in
                    Button(action.label) { act(action) }
                        .buttonStyle(ChipButtonStyle(selected: action == .playNow))
                        .accessibilityHint(action.hint)
                }
            }
        }
        .padding(.horizontal, Theme.Space.sm)
        .padding(.vertical, Theme.Space.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.Palette.surface1))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(tint.opacity(0.35), lineWidth: 1))
        #if os(tvOS)
        .focusSection()
        #endif
    }

    private var tint: Color {
        switch row.tone {
        case .working: return Theme.Palette.accent
        case .ready: return Theme.Palette.ok
        case .info: return Theme.Palette.textSecondary
        case .problem: return Theme.Palette.danger
        }
    }

    private var symbol: String {
        switch row.tone {
        case .working: return "hourglass"
        case .ready: return "play.circle.fill"
        case .info: return "info.circle"
        case .problem: return "exclamationmark.triangle"
        }
    }
}

// MARK: - Announcements

/// Says each new stage of this account's TorBox waits once, for VoiceOver: started, queued, downloading, checking,
/// ready, still preparing, stopped or failed. A new percent or time is never announced, and rows already showing
/// when the page opens are not repeated. Every page shares one desk, so a pushed episode page and the series page
/// under it say each stage once between them, and Ready waits until the tapped play that waited has returned.
/// Invisible and never focusable.
struct TorBoxUsenetWaitAnnouncer: View {
    @ObservedObject private var board: TorBoxUsenetWaitBoard
    @ObservedObject private var desk: TorBoxUsenetWaitAnnouncements

    init(board: TorBoxUsenetWaitBoard = .shared, desk: TorBoxUsenetWaitAnnouncements = .shared) {
        _board = ObservedObject(wrappedValue: board)
        _desk = ObservedObject(wrappedValue: desk)
    }

    private struct Watched: Equatable {
        let statuses: [String: TorBoxUsenetWaitBoard.Status]
        let starting: Set<String>
    }

    var body: some View {
        let statuses = board.statuses(owner: TorBoxUsenetWaitBoard.currentOwner())
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onAppear { desk.attach(statuses) }
            .onDisappear { desk.detach() }
            .onValueChange(of: Watched(statuses: statuses, starting: desk.startingKeys)) { now in
                if let said = desk.news(now.statuses) { Self.post(said) }
            }
    }

    static func post(_ text: String) {
        #if os(macOS)
        AccessibilityNotification.Announcement(text).post()
        #else
        if #available(iOS 17.0, tvOS 17.0, *) {
            AccessibilityNotification.Announcement(text).post()
        } else {
            UIAccessibility.post(notification: .announcement, argument: text)
        }
        #endif
    }
}

// MARK: - A source row's wait

extension CoreStream {
    /// The release this NZB row's TorBox wait belongs to, nil for a row that is not an NZB.
    var torBoxWaitKey: String? {
        guard isUsenet else { return nil }
        return TorBoxUsenetWaitPresentation.key(usenetURLs: usenetURLs, knownHash: usenetKnownHash)
    }
}

extension TorBoxUsenetWaitPage {
    /// An explicit NZB play on this page: waits for TorBox when the account has it.
    mutating func begin(for stream: CoreStream) -> TorBoxUsenetWaitTicket? {
        begin(key: stream.torBoxWaitKey, owner: TorBoxUsenetWaitBoard.currentOwner(),
              torBoxConfigured: DebridPlaybackAvailability.shared.canResolveUsenetRemotely)
    }

    func isWaiting(for stream: CoreStream) -> Bool { isWaiting(key: stream.torBoxWaitKey) }

    func permitsPlayback(_ ticket: TorBoxUsenetWaitTicket?) -> Bool {
        permitsPlayback(ticket, owner: TorBoxUsenetWaitBoard.currentOwner())
    }
}
