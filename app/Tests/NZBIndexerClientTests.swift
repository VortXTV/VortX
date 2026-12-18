// Focused executable checks for the real Newznab parser and request builder.
// Run: bash scripts/test-nzb-indexer-client.sh
import Foundation

@main @MainActor private enum NZBIndexerClientTests {
    static func main() async throws {
        let endpoint = URL(string: "https://api.nzbgeek.example/api")!
        let movie = NZBIndexerClient.Search(title: "A & B + C", imdbID: "tt123", season: nil, episode: nil, isSeries: false)
        let url = try require(NZBIndexerClient.requestURL(endpoint: endpoint, apiKey: "a&b=c", search: movie))
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        check(query.first(where: { $0.name == "apikey" })?.value == "a&b=c", "API key query escaping")
        check(query.first(where: { $0.name == "imdbid" })?.value == "123", "movie request uses Newznab numeric imdb id")
        let series = NZBIndexerClient.Search(title: "Show", imdbID: nil, season: 2, episode: 7, isSeries: true)
        let seriesURL = try require(NZBIndexerClient.requestURL(endpoint: endpoint, apiKey: "key", search: series))
        let sq = URLComponents(url: seriesURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        check(sq.first(where: { $0.name == "t" })?.value == "tvsearch" && sq.first(where: { $0.name == "season" })?.value == "2" && sq.first(where: { $0.name == "ep" })?.value == "7", "series coordinates")
        for (typed, expected) in [("drunkenslug.com", "https://drunkenslug.com/api"),
                                  ("https://ninjacentral.co.za", "https://ninjacentral.co.za/api"),
                                  ("https://ninjacentral.co.za/", "https://ninjacentral.co.za/api"),
                                  ("https://api.nzbgeek.info/api", "https://api.nzbgeek.info/api"),
                                  ("https://indexer.example/newznab/api", "https://indexer.example/newznab/api")] {
            check((try? NZBIndexerEndpointPolicy.validate(typed).get())?.absoluteString == expected,
                  "indexer address \(typed) resolves to its Newznab API")
        }
        check((try? NZBIndexerEndpointPolicy.validate("http://drunkenslug.com").get()) == nil, "cleartext indexer stays rejected")
        let bare = try require(NZBIndexerClient.requestURL(endpoint: URL(string: "https://drunkenslug.com")!, apiKey: "key", search: series))
        check(URLComponents(url: bare, resolvingAgainstBaseURL: false)?.path == "/api", "a saved bare site address queries /api")
        let fallback = try require(NZBIndexerClient.requestURL(endpoint: endpoint, apiKey: "key", search: series, fallback: true))
        check(URLComponents(url: fallback, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "t" })?.value == "search", "generic search fallback")
        let valid = Data("<rss><channel><item><title>Movie.2026.1080p</title><enclosure url='https://index.example/get/1' length='42'/></item><item><title>bad</title><enclosure url='file:///tmp/x'/></item></channel></rss>".utf8)
        let releases = try NZBIndexerClient.parse(data: valid)
        check(releases.count == 1 && releases[0].title == "Movie.2026.1080p" && releases[0].size == 42, "valid movie and unsafe enclosure rejection")
        for code in [100, 101] { do { _ = try NZBIndexerClient.parse(data: Data("<error code='\(code)'/>".utf8)); check(false, "API error \(code)") } catch NZBIndexerClient.Failure.api(let got) { check(got == code, "API error \(code)") } }
        do { _ = try NZBIndexerClient.parse(data: Data("<rss><item>".utf8)); check(false, "malformed XML") } catch { check(true, "malformed XML") }
        let unknown = NZBIndexerClient.Search(title: "Show", imdbID: nil, season: nil, episode: nil, isSeries: true)
        check(NZBIndexerClient.requestURL(endpoint: endpoint, apiKey: "key", search: unknown) == nil, "series without coordinates cannot search movies")
        for xml in ["<html>error</html>", "<!DOCTYPE rss [<!ENTITY test 'a'>]><rss/>"] {
            do { _ = try NZBIndexerClient.parse(data: Data(xml.utf8)); check(false, "reject non-RSS/entities") }
            catch { check(true, "reject non-RSS/entities") }
        }
        let unsafe = Data("<rss><channel><item><title>x</title><enclosure url='https://user:pass@example.com/a'/></item></channel></rss>".utf8)
        check(try NZBIndexerClient.parse(data: unsafe).isEmpty, "reject enclosure userinfo")
        let cleartext = Data("<rss><channel><item><title>x</title><enclosure url='http://index.example/get?apikey=secret'/></item></channel></rss>".utf8)
        check(try NZBIndexerClient.parse(data: cleartext).isEmpty, "indexer cannot downgrade a credential-bearing enclosure to HTTP")
        // The indexer's OWN plain-http link is upgraded, never fetched in clear; another host stays rejected.
        let own = try NZBIndexerClient.parseCounting(data: cleartext, indexerHost: "index.example")
        check(own.releases.first?.enclosureURL.scheme == "https" && own.releases.first?.enclosureURL.host == "index.example", "same-host http link upgraded to https")
        let foreign = try NZBIndexerClient.parseCounting(data: cleartext, indexerHost: "other.example")
        check(foreign.releases.isEmpty && foreign.unlinked == 1, "foreign http link rejected and counted")
        let linkOnly = Data("<rss><channel><item><title>Show.S01E02</title><link>https://index.example/getnzb/2</link></item></channel></rss>".utf8)
        check(try NZBIndexerClient.parse(data: linkOnly).first?.enclosureURL.absoluteString == "https://index.example/getnzb/2", "item link used when there is no enclosure")
        var latin = Data("<?xml version='1.0' encoding='iso-8859-1'?><rss><channel><item><title>Caf".utf8)
        latin.append(0xE9)
        latin.append(contentsOf: Data(".2026</title><enclosure url='https://index.example/get/3'/></item></channel></rss>".utf8))
        check(try NZBIndexerClient.parse(data: latin).first?.title == "Café.2026", "ISO-8859-1 response parsed")
        // A UTF-16 document hides its DTD from the text check; it must still be refused, never parsed.
        let bomb = "<?xml version='1.0' encoding='UTF-16'?><!DOCTYPE rss [<!ENTITY a 'aaaaaaaaaa'><!ENTITY b '&a;&a;&a;&a;&a;'>]><rss><channel><item><title>&b;</title><enclosure url='https://index.example/get/4'/></item></channel></rss>"
        for encoding in [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian] {
            do { _ = try NZBIndexerClient.parse(data: bomb.data(using: encoding)!); check(false, "UTF-16 DTD refused (\(encoding))") }
            catch { check(true, "UTF-16 DTD refused (\(encoding))") }
        }
        let config = NZBIndexerConfig(id: "one", name: "One", endpoint: endpoint.absoluteString)
        try await checkModes(config, movie, series)
        try await checkAutoEpisodes(config)
        try await checkRequestOwnership(config, movie)
        try await checkActivity(config, movie)
        let scope = NZBIndexerStore.captureScope()
        check(NZBIndexerStore.save(config, apiKey: "secret", scope: scope)?.indexers.count == 1, "secure save")
        check(NZBIndexerStore.save(config, apiKey: "", scope: scope) != nil && NZBIndexerStore.apiKey(for: "one", scope: scope) == "secret", "blank edit retains key")
        let account = NZBIndexerStore.metadataAccount(scope)
        let before = Keychain.values[account]
        var moved = config
        moved.endpoint = "https://elsewhere.example/api"
        check(NZBIndexerStore.save(moved, apiKey: "", scope: scope) == nil && Keychain.values[account] == before,
              "an endpoint change never forwards a saved key to a different host")
        CredentialScopeRegistry.shared.owner = .account(UUID())
        let other = NZBIndexerStore.captureScope()
        var manual = config
        manual.searchPlan = NZBSearchPlan(mode: .title, support: .init(title: true))
        let second = NZBIndexerConfig(id: "two", name: "Two", endpoint: "https://second.example/api")
        check(NZBIndexerStore.save(manual, apiKey: "fixture", scope: other) != nil &&
              NZBIndexerStore.save(second, apiKey: "fixture", scope: other) != nil &&
              NZBIndexerStore.load(scope: other).indexers.map(\.searchPlan) == [manual.searchPlan, nil],
              "two indexers retain independent search modes")
        check(NZBIndexerStore.save(manual, apiKey: "", scope: scope) == nil && Keychain.values[account] == before,
              "stale account cannot change search mode")
        CredentialScopeRegistry.shared.owner = scope.capture.scope
        check(NZBIndexerStore.load(scope: scope).indexers.map(\.searchPlan) == [nil],
              "same indexer ID on a second account preserves original automatic search")
        ProfileStore.shared.activeID = UUID()
        check(NZBIndexerStore.save(config, apiKey: "changed", scope: scope) == nil && Keychain.values[account] == before, "profile-switch stale editor cannot write")
        check(NZBIndexerStore.apiKey(for: "one", scope: scope) == nil, "profile-switch stale search cannot read key")
        ProfileStore.shared.activeID = scope.profileID
        CredentialScopeRegistry.shared.generation += 1
        check(NZBIndexerStore.remove(indexerID: "one", scope: scope) == nil, "same-account new-session rejects stale remove")
        let fresh = NZBIndexerStore.captureScope()
        Keychain.failReads = true
        check(NZBIndexerStore.save(config, apiKey: "new", scope: fresh) == nil && Keychain.values[account] == before, "unreadable is not missing")
        Keychain.failReads = false
        Keychain.values[account] = "{bad JSON"
        check(NZBIndexerStore.save(config, apiKey: "new", scope: fresh) == nil && Keychain.values[account] == "{bad JSON", "corrupt document not overwritten")
        Keychain.values[account] = before
        Keychain.failWrites = true
        check(NZBIndexerStore.remove(indexerID: "one", scope: fresh) == nil && Keychain.values[account] == before, "failed secure write preserves record")
        Keychain.failWrites = false
        check(NZBIndexerStore.remove(indexerID: "one", scope: fresh)?.indexers.isEmpty == true && NZBIndexerStore.apiKey(for: "one", scope: fresh) == nil, "remove metadata and key atomically")
        if failures > 0 { exit(1) }
    }
    static func checkActivity(_ config: NZBIndexerConfig, _ movie: NZBIndexerClient.Search) async throws {
        let profiles = ProfileStore.shared
        let sync = VortXSyncManager.shared
        let scope = NZBIndexerStore.captureScope()
        check(!NZBIndexerActivity.permits(scope), "an implicit owner cannot start activity capture")
        profiles.activeID = UserProfile.ownerID
        let account = NZBIndexerStore.metadataAccount(scope)
        defer { Keychain.values.removeValue(forKey: account) }
        _ = try require(NZBIndexerStore.save(config, apiKey: "fixture", scope: scope))
        let other = NZBIndexerConfig(id: "two", name: config.name, endpoint: config.endpoint)
        let revision = try require(NZBIndexerStore.save(other, apiKey: "fixture", scope: scope)).revision
        let activity = NZBIndexerActivity.session
        let current: @MainActor @Sendable () -> Bool = { NZBIndexerStore.isCurrent(scope, revision: revision) }
        func counts() -> NZBIndexerActivity.Counts? {
            activity.snapshot(scope: scope, revision: revision)[config.id]
        }
        let empty = try await NZBIndexerClient.searchResponses(config: config, apiKey: "fixture", search: movie) { _ in
            Data("<rss><channel/></rss>".utf8)
        }
        check(empty.didSearch && empty.usedFallback, "an empty automatic fallback still completed a search")
        activity.record(scope: scope, revision: revision, id: config.id, results: empty.releases.count, isCurrent: current)
        activity.record(scope: scope, revision: revision, id: config.id, results: 3, isCurrent: current)
        activity.record(scope: scope, revision: revision, id: config.id, results: nil, isCurrent: current)
        activity.record(scope: scope, revision: revision, id: config.id, results: 8, isCurrent: { false })
        let expected = NZBIndexerActivity.Counts(completed: 2, results: 3, failures: 1)
        check(counts() == expected, "empty completions, results and failures are separate and stale work is ignored")
        check(activity.snapshot(scope: scope, revision: revision)[other.id] == nil,
              "same name and endpoint do not merge saved indexers")
        check(NZBIndexerActivity().snapshot(scope: scope, revision: revision)[config.id] == nil,
              "a new app session starts empty")
        func hidden(_ message: String) {
            check(counts() == nil && !NZBIndexerActivity.permits(scope), message)
            activity.record(scope: scope, revision: revision, id: config.id, results: 9, isCurrent: current)
        }
        profiles.activeID = nil
        hidden("losing the explicit owner hides totals despite the store fallback")
        profiles.activeID = scope.profileID
        profiles.profiles = []
        hidden("a retired roster member cannot view or accrue totals")
        profiles.profiles = [UserProfile(id: scope.profileID, isKids: true)]
        hidden("Kids cannot view or accrue totals")
        profiles.profiles[0].isKids = false
        profiles.needsPicker = true
        hidden("the profile picker hides totals")
        profiles.needsPicker = false
        profiles.pin = UUID()
        hidden("a PIN challenge hides totals")
        profiles.pin = nil
        sync.accountRestoreState = .restoring
        hidden("an account restore hides totals")
        sync.accountRestoreState = .idle
        sync.isSignedIn = true
        hidden("a sign-in before credential rebind hides device totals")
        sync.isSignedIn = false
        profiles.activeID = UUID()
        check(counts() == nil, "stale settings never reveal another profile's activity")
        activity.record(scope: scope, revision: revision, id: config.id, results: 9, isCurrent: current)
        ProfileStore.shared.activeID = scope.profileID
        check(counts() == expected, "a completion for a retired profile cannot alter counts")
        let changed = try require(NZBIndexerStore.save(config, apiKey: "new", scope: scope))
        activity.record(scope: scope, revision: revision, id: config.id, results: 9, isCurrent: current)
        check(counts() == nil && activity.snapshot(scope: scope, revision: changed.revision)[config.id] == nil,
              "a key edit retires old counts and in-flight reports")
        activity.record(scope: scope, revision: changed.revision, id: config.id, results: 2, isCurrent: { true })
        CredentialScopeRegistry.shared.generation += 1
        check(activity.snapshot(scope: scope, revision: changed.revision)[config.id] == nil &&
              activity.snapshot(scope: NZBIndexerStore.captureScope(), revision: changed.revision)[config.id] == nil,
              "rebinding the same account cannot reuse old activity")
    }
    static func checkRequestOwnership(_ initial: NZBIndexerConfig, _ movie: NZBIndexerClient.Search) async throws {
        let scope = NZBIndexerStore.captureScope()
        let account = NZBIndexerStore.metadataAccount(scope)
        defer { Keychain.values.removeValue(forKey: account) }
        for endpoint in ["https://replacement.example/api", "https://api.nzbgeek.example:8443/api",
                         "https://api.nzbgeek.example/changed", initial.endpoint, nil] {
            var config = initial
            // A key-only replacement interrupts the normal automatic fallback. Others exercise Both.
            if endpoint != initial.endpoint {
                config.searchPlan = NZBSearchPlan(mode: .both, support: .init(title: true, movieID: true))
            }
            let saved = try require(NZBIndexerStore.save(config, apiKey: "fixture", scope: scope))
            let replies = Replies()
            let original = config
            let current: @MainActor @Sendable () -> Bool = { NZBIndexerStore.isCurrent(scope, revision: saved.revision) }
            for _ in 0..<2 {
                do {
                    _ = try await NZBIndexerClient.searchResponses(config: original, apiKey: "fixture", search: movie, isCurrent: current) { url in
                        let body = try await replies.send(url)
                        await MainActor.run {
                            if let endpoint {
                                var replacement = original
                                replacement.endpoint = endpoint
                                _ = NZBIndexerStore.save(replacement, apiKey: "replacement", scope: scope)
                            } else { _ = NZBIndexerStore.remove(indexerID: original.id, scope: scope) }
                        }
                        return original.searchPlan == nil ? Data("<rss><channel/></rss>".utf8) : body
                    }
                    check(false, "changed indexer stops both requests")
                } catch is CancellationError {}
            }
            let calls = await replies.calls
            check(calls.count == 1, "revision check stops the second request and stale first requests")
            check(NZBIndexerStore.apiKey(for: original.id, scope: scope, expectedRevision: saved.revision) == nil &&
                  NZBIndexerStore.save(original, apiKey: "", scope: scope, expectedRevision: saved.revision) == nil &&
                  NZBIndexerStore.remove(indexerID: original.id, scope: scope, expectedRevision: saved.revision) == nil,
                  "stale editor cannot fetch, overwrite or delete the new key")
        }
    }
    /// Scripted RSS only. Record the action rather than a URL containing the request key.
    private actor EpisodeReplies {
        let first: String
        let second: String
        private(set) var actions: [String] = []

        init(_ first: String, _ second: String = "") {
            self.first = first
            self.second = second
        }

        func send(_ url: URL) -> Data {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            actions.append(query?.first(where: { $0.name == "t" })?.value ?? "")
            return Data((actions.count == 1 ? first : second).utf8)
        }
    }

    static func checkAutoEpisodes(_ config: NZBIndexerConfig) async throws {
        let episode = NZBIndexerClient.Search(title: "Example", imdbID: "tt123", season: 2, episode: 3, isSeries: true)
        func rss(_ titles: [String]) -> String {
            let items = titles.enumerated().map { index, title in
                "<item><title>\(title)</title><enclosure url='https://index.example/\(index)'/></item>"
            }
            return "<rss><channel>\(items.joined())</channel></rss>"
        }
        let wrong = rss(["Other.S02E04", "Other.S02E030", "Other.2x05", "Other.Season 3.Complete",
            "Example.Season 2 Episode 4", "Example.S02E04-E06", "Example.S02E02E04", "Example.E04",
            "Example.2x4", "Example.S02E01-720.WEB", "Example.S02E02.S02E04", "Other.S03-S05.Complete"])
        let text = rss(["Example.S02E03", "Other.S02E030", "Example.S02.Pack", "Unmarked", "Other.2x3D",
            "Example.S01-S03.Complete", "Other.S02E01-720.WEB", "Other.S02E02.S02E04", "Example.S02E02-S02E04"])
        let retry = EpisodeReplies(wrong, text)
        let result = try await NZBIndexerClient.searchResponses(config: config, apiKey: "fixture", search: episode) {
            await retry.send($0)
        }
        check(await retry.actions == ["tvsearch", "search"] && result.usedFallback &&
              result.releases.map(\.title) == ["Example.S02E03", "Example.S02E02-S02E04"], "wrong episodes cannot suppress the one strict title fallback")

        let keep = ["Example.S02E03", "Example.2x03", "Example.S02.Complete", "Example.1920x1080",
            "Example.2x4K.WEB", "Example.2x720p",
            "Example.Season 2 Episode 3", "Example.S02E02-E04", "Example.S02E01E03", "Example.S02E01-04",
            "Example.S02-S03.Complete", "Example.S01-S03.Complete", "Example.2x3", "Example.S02E02-S02E04"]
        let mixed = EpisodeReplies(rss(["Other.S02E04", "Other.S03.Pack"] + keep))
        let rows = try await NZBIndexerClient.searchResponses(config: config, apiKey: "fixture", search: episode) {
            await mixed.send($0)
        }
        check(await mixed.actions == ["tvsearch"] && rows.releases.map(\.title) == keep,
              "automatic typed results retain the matching season and unknown labels without admitting conflicting coordinates")

        let changed = EpisodeReplies(wrong, text)
        var current = true
        do {
            _ = try await NZBIndexerClient.searchResponses(config: config, apiKey: "fixture", search: episode, isCurrent: { current }) {
                let body = await changed.send($0)
                await MainActor.run { current = false }
                return body
            }
            check(false, "withdrawn lookup must not proceed")
        } catch is CancellationError {
            check(await changed.actions == ["tvsearch"], "withdrawal after a conflicting result stops the fallback")
        }

        var restricted = config
        restricted.searchPlan = NZBSearchPlan(mode: .auto, support: .init(episodeID: true))
        let unsupported = EpisodeReplies(wrong, text)
        let none = try await NZBIndexerClient.searchResponses(config: restricted, apiKey: "fixture", search: episode) {
            await unsupported.send($0)
        }
        check(await unsupported.actions == ["tvsearch"] && none.releases.isEmpty,
              "an explicitly unsupported title search cannot follow an episode mismatch")

        let invalid = "<rss><channel><item><title>Other.S02E04</title></item></channel></rss>"
        let mixedError = wrong.replacingOccurrences(of: "</channel>",
            with: "<newznab:error xmlns:newznab='urn:test' code='100'/></channel>")
        for body in [mixedError, "<error code='100'/>", "<error code='0203'/>", "<rss><channel/>",
            "<rss><channel><error code='203'/></channel></rss>", invalid, "<rss><"] {
            let replies = EpisodeReplies(body, text)
            let answer = try? await NZBIndexerClient.searchResponses(config: config, apiKey: "fixture", search: episode) {
                await replies.send($0)
            }
            check(await replies.actions == ["tvsearch"] && answer?.releases.isEmpty != false,
                  "refused, malformed or unusable episode responses cannot authorise another request")
        }
        let denied = EpisodeReplies("<error code='203'/>", text)
        let refusal = try? await NZBIndexerClient.searchResponses(config: restricted, apiKey: "fixture", search: episode) {
            await denied.send($0)
        }
        check(await denied.actions == ["tvsearch"] && refusal == nil, "203 cannot override a disabled title operation")
        let unavailable = EpisodeReplies("<error code='203'/>", text)
        let titleOnly = try await NZBIndexerClient.searchResponses(config: config, apiKey: "fixture", search: episode) {
            await unavailable.send($0)
        }
        check(await unavailable.actions == ["tvsearch", "search"] && titleOnly.releases.map(\.title) == ["Example.S02E03", "Example.S02E02-S02E04"],
              "an unsupported typed operation keeps the original title fallback")
    }

    private actor Replies {
        var calls: [[String: String]] = []
        func send(_ url: URL) throws -> Data {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let params = Dictionary(uniqueKeysWithValues: query.filter { $0.name != "apikey" }.map { ($0.name, $0.value ?? "") })
            calls.append(params)
            let name = params["t"] == "search" ? "Extra" : "First"
            return Data("""
                <rss><channel>
                <item><title>Shared.S02E07</title><enclosure url="https://index.example/shared"/></item>
                <item><title>\(name).S02E07</title><enclosure url="https://index.example/\(name)"/></item>
                <item><title>Wrong.S02E08</title><enclosure url="https://index.example/wrong"/></item>
                </channel></rss>
                """.utf8)
        }
    }
    static func checkModes(_ initial: NZBIndexerConfig, _ movie: NZBIndexerClient.Search, _ series: NZBIndexerClient.Search) async throws {
        let caps = try NZBIndexerClient.parseCaps(data: Data("""
            <caps><searching><search available="yes" supportedParams="q"/>
            <movie-search available="no" supportedParams="imdbid"/>
            <tv-search available="yes" supportedParams=" IMDbID, Season, EP "/></searching></caps>
            """.utf8))
        let support = NZBSearchSupport(title: true, movieID: false, episodeID: true)
        check(caps.support == support, "only declared search parameters allow overrides")
        let mixed = try NZBIndexerClient.parseCaps(data: Data("""
            <caps><extension><search available="yes" supportedParams="q"/></extension>
            <searching><movie-search available="no"/><movie-search available="yes" supportedParams="imdbid"/>
            </searching></caps>
            """.utf8))
        check(mixed.support == NZBSearchSupport(), "conflicting or nested extensions cannot grant an override")
        let legacy = try JSONEncoder().encode(initial)
        check(try JSONDecoder().decode(NZBIndexerConfig.self, from: legacy).searchPlan == nil, "legacy config remains automatic")
        var config = initial
        config.searchPlan = NZBSearchPlan(mode: .both, support: support)
        let saved = try JSONEncoder().encode(config)
        check(try JSONDecoder().decode(NZBIndexerConfig.self, from: saved) == config, "mode saved per indexer")
        let replies = Replies()
        let episode = NZBIndexerClient.Search(title: series.title, imdbID: "tt123", season: 2, episode: 7, isSeries: true)
        let result = try await NZBIndexerClient.searchResponses(config: config, apiKey: "fixture", search: episode, send: { try await replies.send($0) })
        check(result.didSearch && result.releases.map(\.title) == ["Shared.S02E07", "First.S02E07", "Extra.S02E07"], "both merges in ID order and checks the episode")
        var calls = await replies.calls
        check(calls.count == 2 && calls[0]["imdbid"] == "123" && calls[0]["q"] == nil && calls[0]["ep"] == "7", "ID-only episode request")
        check(calls.last?["q"] == "Show S02E07" && calls.last?["imdbid"] == nil, "generic title request")
        let interrupted = try await NZBIndexerClient.searchResponses(config: config, apiKey: "fixture", search: episode) { url in
            if URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "q" }) == true {
                throw NZBIndexerClient.Failure.transport
            }
            return try await Replies().send(url)
        }
        check(interrupted.releases.map(\.title) == ["Shared.S02E07", "First.S02E07"], "failed title request preserves valid ID results")
        config.searchPlan = NZBSearchPlan(mode: .id, support: support)
        for unsupported in [movie, series] {
            let skipped = try await NZBIndexerClient.searchResponses(config: config, apiKey: "fixture", search: unsupported, send: { try await replies.send($0) })
            check(!skipped.didSearch && skipped.releases.isEmpty, "skipped IDs and unsupported kinds are not searches")
        }
        config.searchPlan = NZBSearchPlan(mode: .title, support: support)
        _ = try await NZBIndexerClient.searchResponses(config: config, apiKey: "fixture", search: movie, send: { try await replies.send($0) })
        calls = await replies.calls
        check(calls.count == 3 && calls.last?["t"] == "search" && calls.last?["imdbid"] == nil, "title mode issues exactly one supported query")
    }
    static var failures = 0
    static func check(_ condition: Bool, _ label: String) { if condition { print("PASS  \(label)") } else { failures += 1; print("FAIL  \(label)") } }
    static func require<T>(_ value: T?) throws -> T { guard let value else { throw NSError(domain: "NZBIndexerClientTests", code: 1) }; return value }
}
