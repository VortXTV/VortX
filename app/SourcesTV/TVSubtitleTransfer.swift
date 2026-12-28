import SwiftUI
import os

/// One explicitly opened TV panel. A phone can submit timed text once. Only the original
/// panel can authorize mounting it, while the original viewer and physical load are live.
@MainActor
final class TVSubtitleTransfer: ObservableObject {
    typealias Transport = ProfilePickerToolsLANTransfer
    typealias Policy = ProfilePickerToolsTransferPolicy
    enum Phase: Equatable {
        case idle, starting, waiting, checking, review(Int), closed, unavailable, unreadable
    }

    final class Lifetime: Sendable {
        private let allowed = OSAllocatedUnfairLock(initialState: true)
        var active: Bool { allowed.withLock { $0 } }
        func retire() { allowed.withLock { $0 = false } }
    }

    struct File: Sendable {
        let source: PlayerLocalSubtitleSource
        let title: String
        let subtitleKey: String
        let isManualTransfer: Bool
        fileprivate let lifetime: Lifetime
        func retire() { lifetime.retire() }

        /// Reopening a confirmed season copy gets a new renderer lifetime. The stored
        /// receipt is still revocable on deletion, replacement or a change of viewer.
        static func saved(_ file: ViewerSubtitleFile.Loaded) -> Self? {
            let lifetime = Lifetime()
            guard let source = PlayerLocalSubtitleSource(data: file.source.data, format: file.source.format,
                identityURL: file.source.identityURL, permitsUse: { lifetime.active && file.source.permitsUse() })
            else { return nil }
            return Self(source: source, title: file.title, subtitleKey: file.subtitleKey,
                        isManualTransfer: false, lifetime: lifetime)
        }
    }

    @Published private(set) var phase = Phase.idle
    var ticket: UUID? { transport?.owner.operationID }
    var qrImage: CGImage? { phase == .waiting ? transport?.publication?.qrImage : nil }
    private let dependencies: Transport.Dependencies
    private var transport: Transport?
    private var lifetime: Lifetime?
    private var pending: File?
    private var approval: (@MainActor (File) -> Void)?

    init(dependencies: Transport.Dependencies = .production) { self.dependencies = dependencies }

    func start(live: @escaping @MainActor @Sendable () -> Bool,
               permitsUse: @escaping @Sendable () -> Bool,
               confirmed: @escaping @MainActor (File) -> Void) {
        cancel()
        guard live(), permitsUse() else { phase = .closed; return }
        let owner = Policy.Owner(sessionID: UUID(), routeID: UUID(), operationID: UUID(), credentialGeneration: UUID())
        let scope = Lifetime()
        lifetime = scope
        let permit: @Sendable () -> Bool = { scope.active && permitsUse() }
        phase = .starting
        approval = confirmed
        do {
            let adapter = try Transport(owner: owner, mode: .subtitle, liveGrant: { candidate in
                candidate == owner && permit() && live()
            }, input: .receive { [weak self] input in
                await self?.receive(input, lifetime: scope, permit: permit)
            }, onChange: { [weak self] id in
                self?.changed(id)
            }, dependencies: dependencies)
            transport = adapter
            try adapter.start()
        } catch { finish(.unavailable) }
    }

    private func changed(_ owner: Policy.Owner) {
        guard let transport, transport.owner == owner else { return }
        if transport.failure != nil { finish(.unavailable) }
        else if transport.stage == .closed { finish(.closed) }
        else if phase == .starting && transport.publication != nil { phase = .waiting }
        else if phase == .waiting && transport.stage == .preparing { phase = .checking }
    }

    private func receive(_ input: Policy.ImmutableInput, lifetime: Lifetime,
                         permit: @escaping @Sendable () -> Bool) async {
        guard let transport, input.owner == transport.owner, permit() else { return }
        let result = await Task.detached(priority: .userInitiated) {
            Self.prepare(input.bytes, lifetime: lifetime, permit: permit)
        }.value
        guard !Task.isCancelled, transport === self.transport, permit() else { return }
        guard let (file, count) = result else { finish(.unreadable); return }
        do {
            try transport.showReview(owner: input.owner)
            pending = file
            phase = .review(count)
        } catch { finish(.closed) }
    }

    /// The phone deliberately sends only UTF-8 SRT. Bound line splitting before the shared parser
    /// decodes, strips markup, checks cue timing and emits a new, non-fetchable local source.
    nonisolated private static func prepare(_ data: Data, lifetime: Lifetime,
                                           permit: @escaping @Sendable () -> Bool) -> (File, Int)? {
        guard permit(), data.count <= SubtitleTimingContract.VIEWER_FILE_MAX_BYTES,
              data.starts(with: [49, 10]), !data.contains(0), String(data: data, encoding: .utf8) != nil else { return nil }
        var lines = 0, width = 0
        for byte in data {
            if byte == 10 {
                lines += 1
                width = 0
            } else { width += 1 }
            guard width <= 16_384, lines <= 100_000 else { return nil }
        }
        guard permit(), case .success(let file) = ViewerSubtitleFile.load(data,
            fileName: String(localized: "From your device"), permitsUse: permit), permit() else { return nil }
        // The plain SRT writer terminates every cue with a blank line.
        var count = 0, newline = false
        for byte in file.source.data {
            if newline && byte == 10 { count += 1 }
            newline = byte == 10
        }
        // Use the renderer's private companion path, which can revoke a track even after Off.
        return (File(source: file.source, title: file.title, subtitleKey: "file:download:tv:" + file.subtitleKey,
                     isManualTransfer: true, lifetime: lifetime), count)
    }

    func confirm(_ ticket: UUID) {
        guard self.ticket == ticket, case .review = phase, let transport, let pending, let approval else { return }
        do {
            try transport.authorizeSubtitleConfirmation(owner: transport.owner)
            guard pending.source.permitsUse() else { finish(.closed); return }
            lifetime = nil // The approved file now owns retirement.
            finish(.idle)
            approval(pending)
        } catch { finish(.closed) }
    }

    func cancel() {
        if phase != .idle { finish(.idle) }
    }

    private func finish(_ state: Phase) {
        lifetime?.retire()
        lifetime = nil
        pending = nil
        approval = nil
        let retiring = transport
        transport = nil
        retiring?.retire()
        phase = state
    }
}

struct TVSubtitleTransferCode: View {
    let image: CGImage

    var body: some View {
        Image(decorative: image, scale: 1)
            .resizable().interpolation(.none).scaledToFit()
            .frame(width: 294, height: 294)
            .padding(26).background(.white, in: RoundedRectangle(cornerRadius: 16))
            .frame(maxWidth: .infinity)
            .privacySensitive()
            .accessibilityHidden(true)
    }
}
