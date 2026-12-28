import Foundation

/// One short-lived, on-device lookup of the installed manifest declarations. No provider
/// response, transport, credential, result row or playback authority can be stored here.
@MainActor
final class FocusedSourceLookup {
    typealias Plan = VortxProviderLegPolicy.SourceLookup

    struct Target: Equatable, Sendable {
        let id: String
        let type: String
        let videoID: String

        init?(type: String, id: String, videoID: String? = nil) {
            guard (9...12).contains(id.utf8.count), id.hasPrefix("tt"),
                  id.utf8.dropFirst(2).allSatisfy({ (48...57).contains($0) }),
                  id.utf8.dropFirst(2).contains(where: { $0 != 48 }) else { return nil }
            let video = videoID ?? id
            switch type {
            case "movie":
                guard video == id else { return nil }
            case "series":
                guard video.utf8.count <= 24 else { return nil }
                let fields = video.split(separator: ":", omittingEmptySubsequences: false)
                guard fields.count == 3, fields[0] == id,
                      let season = Int(fields[1]), (0...9999).contains(season),
                      let episode = Int(fields[2]), (1...99999).contains(episode),
                      video == "\(id):\(season):\(episode)" else { return nil }
            default: return nil
            }
            self.id = id
            self.type = type
            self.videoID = video
        }

        var request: VortxResourceRequest { .init(resource: .meta, type: type, id: id) }
        var stream: VortxResourceRequest { .init(resource: .stream, type: type, id: videoID) }
    }

    static let dwell: Duration = .milliseconds(850)
    static let lifetime: Duration = .seconds(20)

    private struct Entry {
        let id: UUID
        var observer: UUID
        let target: Target
        let started: ContinuousClock.Instant
        let isCurrent: @MainActor () -> Bool
        var ready: (plan: Plan, at: ContinuousClock.Instant)?
        var adopted = false
    }

    private var entry: Entry?
    var ticket: UUID? { entry?.id }
    var observer: UUID? { entry?.observer }

    func begin(_ target: Target, now: ContinuousClock.Instant = .now,
               isCurrent: @escaping @MainActor () -> Bool) -> UUID? {
        entry = nil
        guard isCurrent() else { return nil }
        let id = UUID()
        entry = Entry(id: id, observer: id, target: target, started: now, isCurrent: isCurrent)
        return id
    }

    func settle(_ id: UUID, now: ContinuousClock.Instant = .now, prepare: (Target) -> Plan?) {
        guard let active = entry, active.id == id, active.ready == nil,
              now - active.started >= Self.dwell else { return }
        guard now - active.started < Self.lifetime, active.isCurrent(),
              let plan = prepare(active.target), active.isCurrent(), entry?.id == id else {
            if entry?.id == id { entry = nil }
            return
        }
        entry?.ready = (plan, now)
    }

    /// A confirmed tap can dismiss the preview before its Detail page appears.
    func adopt(_ target: Target) {
        guard entry?.target == target, entry?.ready != nil else { return }
        entry?.adopted = true
    }

    /// Quick View inherits the original expiration and preparation. A delayed
    /// disappearance from the poster must not cancel the new presentation.
    func transfer(_ target: Target, now: ContinuousClock.Instant = .now) -> UUID? {
        guard let active = entry, active.target == target, active.adopted,
              let ready = active.ready, now >= ready.at, now - ready.at < Self.lifetime,
              active.isCurrent(), entry?.id == active.id else { return nil }
        entry?.adopted = false
        entry?.observer = UUID()
        return observer
    }

    func leave(_ id: UUID) {
        if entry?.observer == id, entry?.adopted == false { entry = nil }
    }

    func clear() { entry = nil }

    func take(action: VortxJSON, fresh: Bool, now: ContinuousClock.Instant = .now) -> Plan? {
        func matches(_ path: VortxJSON?, _ request: VortxResourceRequest) -> Bool {
            path?["resource"] == .string(request.resource.rawValue) && path?["type"] == .string(request.type)
                && path?["id"] == .string(request.id) && path?["extra"] == .array([])
        }
        guard !fresh, let target = entry?.target, action["action"] == .string("Load"),
              action["args"]?["model"] == .string("MetaDetails"), let args = action["args"]?["args"],
              args["liveProvider"] == nil, args["onDemandProvider"] == nil, matches(args["metaPath"], target.request),
              matches(args["streamPath"], target.stream) else { clear(); return nil }
        return take(request: target.request, stream: target.stream, fresh: fresh, now: now)
    }

    func take(request: VortxResourceRequest, stream: VortxResourceRequest?, fresh: Bool,
              now: ContinuousClock.Instant = .now) -> Plan? {
        guard let active = entry else { return nil }
        entry = nil
        guard !fresh, let ready = active.ready, now >= ready.at, now - ready.at < Self.lifetime,
              active.target.request == request, active.target.stream == stream, active.isCurrent() else { return nil }
        return ready.plan
    }
}
