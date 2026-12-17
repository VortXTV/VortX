import Foundation

/// Only an explicit edit can post. A receipt always describes a single destination, never the whole fan-out.
enum SkipDBClient {
    enum Destination: String, Sendable {
        case primary = "VortX", community = "Community", custom = "Custom"
    }

    enum Outcome: String, Sendable {
        case submitted = "submitted", approved = "approved", pending = "pending review"
        case duplicate = "already approved", conflict = "overlapping edit", invalid = "check segment"
        case limited = "try later", rejected = "rejected", uncertain = "unconfirmed", cancelled = "cancelled"
    }

    struct Receipt: Sendable {
        let destination: Destination
        let outcome: Outcome
        var line: String { "\(destination.rawValue) \(outcome.rawValue)" }
    }

    struct Report: Sendable {
        let receipts: [Receipt]
        var stored: Bool {
            receipts.contains { $0.destination == .primary && ($0.outcome == .submitted || $0.outcome == .approved) }
        }
        var message: String { receipts.map(\.line).joined(separator: " · ") }
    }

    /// Snapshot what the user saw before tapping Submit. Never silently retarget a contribution.
    struct Destinations: Sendable {
        let communityKey: String?
        let customBase: String?
        let customKey: String?

        static func configured() -> Self {
            .init(communityKey: ApiKeys.skipDBKey(), customBase: CustomSkipProvider.baseURL(), customKey: ApiKeys.customSkipKey())
        }

        var customIsCommunity: Bool {
            guard let customBase, let url = URL(string: customBase)?.standardized else { return false }
            return url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "api.skipdb.tv"
                && (url.port == nil || url.port == 443) && url.path.allSatisfy { $0 == "/" }
        }

        var enabled: [Destination] {
            var result: [Destination] = [.primary]
            if communityKey != nil { result.append(.community) }
            if let customBase, URL(string: customBase) != nil, communityKey == nil || !customIsCommunity {
                result.append(.custom)
            }
            return result
        }

        func summary(for edit: SkipEditPolicy.Submission) -> String {
            if enabled.count > 1, !edit.compatible { return "Send to VortX only · Check length for other destinations" }
            return "Send to " + enabled.map(\.rawValue).joined(separator: " · ")
        }

        func matches(_ active: Self, for leg: Destination) -> Bool {
            switch leg {
            case .primary: true
            case .community: communityKey == active.communityKey
            case .custom: customBase == active.customBase && customKey == active.customKey
            }
        }
    }

    /// The same episode at the same position on another release is a different edit.
    struct Editor {
        let id = UUID()
        let credential = CredentialScopeRegistry.shared.capture()
        let destinations = Destinations.configured()
        let meta: PlaybackMeta
        let load: PlayerLoadToken
        let session: String
        let sourceGeneration: Int
        let episodeGeneration: Int

        func owns(load: PlayerLoadToken?, session: String, sourceGeneration: Int, episodeGeneration: Int) -> Bool {
            self.load == load && self.session == session && self.sourceGeneration == sourceGeneration
                && self.episodeGeneration == episodeGeneration && CredentialScopeRegistry.shared.isCurrent(credential)
        }
    }

    /// Never relay the viewing payload, bearer header or signature to a redirect target.
    final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    @MainActor private static func post(_ request: URLRequest) async throws -> (Int, Data) {
        let (data, response) = try await URLSession.shared.data(for: request, delegate: NoRedirect())
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    /// Parse only fixed protocol tokens. Untrusted messages and transport details never reach logs or UI.
    static func outcome(_ code: Int, _ body: Data) -> Outcome {
        struct Reply: Decodable {
            let status: String?
            let ok: Bool?
            let error: String?
            let conflicting_segment_id: Int?
        }
        let reply = try? JSONDecoder().decode(Reply.self, from: body)
        switch code {
        case 0: return .uncertain
        case 400, 422: return .invalid
        case 409:
            if reply?.status == "already_approved" { return .duplicate }
            return (reply?.conflicting_segment_id ?? 0) > 0 ? .conflict : .rejected
        case 429: return .limited
        case 200..<300:
            if reply?.ok == false || reply?.error != nil { return .rejected }
            switch reply?.status {
            case "approved": return .approved
            case "pending": return .pending
            case "already_approved": return .duplicate
            case "failed", "rejected", "error": return .rejected
            case nil, "submitted", "accepted", "ok":
                if code == 202 { return .pending }
                return (body.isEmpty || reply?.ok == true || reply?.status != nil) ? .submitted : .uncertain
            default: return .uncertain
            }
        default: return .rejected
        }
    }

    @MainActor static func submit(
        _ edit: SkipEditPolicy.Submission, to destinations: Destinations, current: @escaping @MainActor () -> Bool,
        lookupDuration: Double? = nil,
        configured: @escaping @MainActor () -> Destinations = Destinations.configured,
        transport: @escaping @MainActor (URLRequest) async throws -> (Int, Data) = post
    ) async -> Report {
        @MainActor func send(_ leg: Destination) async -> Receipt? {
            guard destinations.enabled.contains(leg) else { return nil }
            func result(_ outcome: Outcome) -> Receipt { .init(destination: leg, outcome: outcome) }
            guard edit.issue == nil, let start = edit.startMs, let end = edit.endMs,
                  leg == .primary || edit.compatible else { return result(.invalid) }
            var body: [String: Any] = ["imdb_id": edit.imdbId, "segment_type": edit.kind, "start_ms": start, "end_ms": end]
            body["season"] = edit.season
            body["episode"] = edit.episode
            body["duration_ms"] = edit.durationMs
            let endpoint: String
            let key: String?
            switch leg {
            case .primary: endpoint = "https://skip.vortx.tv/skip/contribute"; key = nil
            case .community: endpoint = "https://api.skipdb.tv/api/segments"; key = destinations.communityKey
            case .custom:
                guard let base = destinations.customBase else { return result(.cancelled) }
                endpoint = base + "/api/segments"
                key = destinations.customKey
            }
            guard let url = URL(string: endpoint), url.user == nil, url.password == nil, url.query == nil,
                  url.fragment == nil, let payload = try? JSONSerialization.data(withJSONObject: body) else { return result(.invalid) }
            var request = URLRequest(url: url, timeoutInterval: 10)
            request.httpMethod = "POST"
            request.httpBody = payload
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            if leg == .primary { VortXEdgeAuth.sign(&request) }
            guard !Task.isCancelled, current(), leg == .primary || destinations.matches(configured(), for: leg),
                  current() else { return result(.cancelled) }
            do {
                let (status, data) = try await transport(request)
                let reply = outcome(status, data)
                if reply == .submitted || reply == .approved || reply == .duplicate {
                    // Retire each accepted cut even if the editor closed or a different provider failed.
                    let seconds = lookupDuration ?? Double(edit.durationMs ?? 0) / 1000
                    await invalidate(edit, duration: seconds, at: leg, destinations: destinations)
                }
                return result(reply)
            } catch {
                // A timeout after sending is not proof that the server rejected the edit. Never replay it.
                return result(.uncertain)
            }
        }

        async let primary = send(.primary)
        async let community = send(.community)
        async let custom = send(.custom)
        return await Report(receipts: [primary, community, custom].compactMap { $0 })
    }

    private static func invalidate(_ edit: SkipEditPolicy.Submission, duration: Double,
                                   at leg: Destination, destinations: Destinations) async {
        guard duration.isFinite, duration >= 0, duration <= Double(Int32.max) else { return }
        if leg == .primary {
            let key = SkipTimestampService.vortxCacheKey(imdbId: edit.imdbId, season: edit.season,
                                                         episode: edit.episode, durationSeconds: duration)
            await SkipTimestampStore.shared.invalidate(for: key)
            return
        }
        // A public endpoint set as the custom provider has two read keys but one submission.
        let bases: [String?] = destinations.customIsCommunity ? [nil, destinations.customBase]
            : [leg == .community ? nil : destinations.customBase]
        for base in bases {
            if let lookup = SkipDBLookup(imdbId: edit.imdbId, season: edit.season, episode: edit.episode,
                                         durationSeconds: duration, customBase: base) {
                await SkipTimestampStore.shared.invalidate(for: lookup.cacheKey)
            }
        }
    }
}
