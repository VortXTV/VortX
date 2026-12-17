import Foundation
import CryptoKit

@MainActor
enum JellyfinWatchPlayback {
    private static var inFlight = Set<String>()

    static func run(target: PlaybackMutationTarget, stream: CoreStream, route: URL, meta: PlaybackMeta,
                    duration: Double, loadCurrent: @escaping @Sendable () -> Bool,
                    current: () -> Bool, position: () -> Double) async {
        guard stream.mediaServerLinkedFile == true, stream.mediaServerSelectionID != nil,
              stream.mediaServerPlaybackURL == route, case .native(let binding?) = target,
              let owner = MediaServerOwner.watchOwner, owner.target == target,
              let hit = MediaServerCoordinator.shared.watchSelection(route: route, owner: owner),
              stream.vortxProvider == hit.serverId.uuidString, let title = hit.watchTitle,
              let version = hit.watchVersion, let size = hit.sizeBytes, let durationMS = hit.durationMS else { return }
        let store = MediaServerStore.shared
        guard let record = store.servers.first(where: { $0.id == hit.serverId }),
              let key = store.watchKey(record, profile: binding.profileID),
              let grant = UserDefaults.standard.string(forKey: key), UUID(uuidString: grant) != nil,
              let base = record.urls.first.flatMap(MediaServerResolve.normalizedBase),
              URL(string: base)?.scheme?.lowercased() == "https" else { return }
        let file = JellyfinWatchFile(user: record.userId, device: MediaServerStore.deviceId, item: hit.itemId,
            title: title, series: hit.watchSeries, season: hit.watchSeason, episode: hit.watchEpisode,
            size: size, durationMS: durationMS, version: version, container: hit.container)
        guard file.matches(title: meta.libraryId, video: meta.videoId, type: meta.type,
                           season: meta.season, episode: meta.episode, duration: duration),
              let data = try? JSONEncoder().encode([hit.editionKey, title, meta.videoId, hit.watchSeries ?? "",
                                                    String(size), String(durationMS), version]) else { return }
        let edition = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let permitted: @Sendable () -> Bool = {
            loadCurrent() && UserDefaults.standard.string(forKey: key) == grant &&
                CommunityStreamGateway.shared.isCurrentJellyfinRoute(route)
        }
        var refused = false
        func active() -> Bool {
            !refused && !Task.isCancelled && current() && owner == MediaServerOwner.watchOwner
                && owner.allows(record.id) && permitted()
        }
        func local() -> JellyfinWatchMark? {
            guard active() else { return nil }
            return JellyfinWatchHistory.read(CoreBridge.shared.nativePlaybackSnapshot(),
                                             title: title, video: meta.videoId, type: meta.type)
        }
        let marksKey = key + ".marks"
        func reconcile() async -> Bool? {
            let identity = key + edition
            guard local() != nil, inFlight.insert(identity).inserted else { return nil }
            defer { inFlight.remove(identity) }
            let defaults = UserDefaults.standard
            let previous = (defaults.dictionary(forKey: marksKey) as? [String: Bool])?[edition]
            let agreement = await file.sync(previous: previous, current: active, local: { local() },
                apply: { reviewed, watched in
                    guard active() else { return false }
                    return await CoreBridge.shared.applyJellyfinWatch(meta, watched: watched, target: target,
                                                                     reviewed: reviewed, current: permitted)
                }, denied: { refused = true }, request: { method, path in
                    guard active(), let url = URL(string: base + path), let token = store.token(for: record.id),
                          let auth = MediaServerAuth.jellyfinHeader(token: token), active() else { return nil }
                    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
                    request.httpMethod = method
                    request.setValue(auth, forHTTPHeaderField: "Authorization")
                    request.setValue("application/json", forHTTPHeaderField: "Accept")
                    let result = await fetch(request)
                    guard active() else { return nil }
                    // A denied watch operation should not invalidate a separately authorised playing file.
                    if result?.status == 401 || result?.status == 403 { refused = true }
                    return result?.body
                })
            guard let agreement, active() else { return nil }
            if agreement != previous {
                var marks = defaults.dictionary(forKey: marksKey) as? [String: Bool] ?? [:]
                if marks.count >= 512, marks[edition] == nil, let old = marks.keys.first { marks.removeValue(forKey: old) }
                marks[edition] = agreement
                defaults.set(marks, forKey: marksKey)
            }
            return agreement
        }

        while active() {
            let agreed = await reconcile()
            guard active() else { return }
            // The native watch flag decides completion. Playback position affects polling cadence only.
            let nearEnd = position() >= duration * 0.88
            do { try await Task.sleep(for: .seconds(agreed == false && nearEnd ? 8 : 30)) }
            catch { return }
        }
    }

    private nonisolated static func fetch(_ request: URLRequest) async -> (status: Int, body: Data?)? {
        do {
            try Task.checkCancellation()
            let (bytes, response) = try await MediaServerAuth.client.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            guard http.statusCode == 200 || (http.statusCode == 204 && request.httpMethod != "GET") else {
                return (http.statusCode, nil)
            }
            var body = Data()
            for try await byte in bytes {
                guard !Task.isCancelled, body.count < 1_048_576 else { return nil }
                body.append(byte)
            }
            return (http.statusCode, body)
        } catch { return nil }
    }
}
