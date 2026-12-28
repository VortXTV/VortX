#if SERVER_LIBRARY_FIXTURES
import Foundation

extension MediaServerAuthorizationTests {
    static func library(_ record: MediaServerRecord) async throws {
        let data = #"""
        {"Items":[{"Id":"second","Name":"A + B","Type":"Movie","ProviderIds":{"Tmdb":"71"},"UserData":{"Played":true}}],"StartIndex":48,"TotalRecordCount":90}
        """#
        ServerFixture.reset()
        store.add(record, token: token)
        let owner = MediaServerOwner.current!
        let memory = ServerLibraryMemory()
        let session = ServerLibrarySession(owner: owner, server: record.id, memory: memory)
        let movie = ServerLibrary.Credit(type: "movie", id: "tmdb:71")
        var sibling = record
        sibling.id = UUID()
        store.servers.append(sibling)
        let choices = ServerLibraryChoice.options()
        check(choices.count == 2 && choices[0].name != choices[1].name &&
              choices[0].id == record.id && choices[1].id == sibling.id,
              "two identically named servers have distinct labels and exact grants")
        store.servers.removeLast()
        sibling.id = record.id
        sibling.urls = ["https://second.fixture.invalid"]
        store.servers.append(sibling)
        session.load(.init())
        try await wait { !session.loading }
        check(ServerLibraryChoice.options().isEmpty && ServerFixture.edit { $0.requests.isEmpty },
              "conflicting records for one server ID can neither browse nor grant roles")
        store.servers.removeLast()
        let query = ServerLibrary.Query(offset: 48)
        check(ServerFixture.edit { $0.requests.isEmpty } && session.page == nil, "constructing browser or checking roles makes no requests")
        ServerFixture.edit { $0.payload = data }
        session.load(query)
        try await wait { !session.loading }
        let request = ServerFixture.edit { $0.requests.first! }
        let params = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
        check(single(request) && request.url?.absoluteString.hasPrefix(base + "/Items?") == true &&
              params.contains(.init(name: "UserId", value: "user1")) &&
              params.contains(.init(name: "IncludeItemTypes", value: "Movie")) &&
              params.contains(.init(name: "StartIndex", value: "48")) &&
              params.first(where: { $0.name == "Fields" })?.value?.contains("PlayAccess") == true &&
              params.contains(.init(name: "Limit", value: String(ServerLibrary.limit))) &&
              session.page?.rows.first?.played == true && session.page?.next == 49 &&
              ServerFixture.edit { $0.requests.count == 1 && $0.previews.isEmpty },
              "one authorized page with bounded cursor, no more pages, posters or progress requests")
        session.remember("second")
        check(memory.position(owner, record.id, kind: .movie) == .init(offset: 48, anchor: "second") &&
              memory.position(owner, record.id, kind: .series) == .init(), "remembered selection is specific to a shelf")
        check(memory.credits(owner, record.id) == [movie] && memory.credits(owner, UUID()).isEmpty,
              "typed credits scoped to one server")
        let role = ServerLibraryRole(server: choices[0], credit: movie)
        check(role.current(in: memory), "a returned typed source can open a role")
        let eligible = choices[0].known(in: memory)
        check(eligible.contains(movie) && !eligible.contains(.init(type: "series", id: movie.id)) &&
              choices[1].known(in: memory).isEmpty, "credit picker retains exact type and ignores a removed sibling")
        ServerFixture.reset()
        ServerFixture.edit { $0.hold = true }
        session.load(.init(search: "old"))
        try await wait { ServerFixture.edit { $0.held != nil } }
        let previous = ServerFixture.edit { $0 }
        ServerFixture.reset()
        ServerFixture.edit { $0.payload = #"{"Items":[{"Id":"new","Name":"A + B","Type":"Movie"}]}"# }
        session.load(.init(search: "A + B&user=other"))
        try await wait { !session.loading }
        let searched = ServerFixture.edit { $0.requests.first!.url! }
        check(searched.absoluteString.contains("%2B") && searched.absoluteString.contains("%26") &&
              session.page?.rows.map(\.id) == ["new"], "search strings remain one query value and replace an in-flight request")
        previous.held?.respond(previous)
        await Task.yield()
        check(session.page?.rows.map(\.id) == ["new"] && memory.position(owner, record.id, kind: .movie).offset == 48,
              "late responses and search results do not replace browsing position")
        ServerFixture.reset()
        ServerFixture.edit { $0.hold = true }
        session.load(.init())
        try await wait { ServerFixture.edit { $0.held != nil } }
        session.cancel()
        check(!session.loading && session.page == nil, "cancel leaves no pending publication")
        ServerFixture.reset()
        ServerFixture.edit { $0.status = 403 }
        session.load(.init())
        try await wait { !session.loading }
        check(session.page == nil && memory.credits(owner, record.id).isEmpty &&
              session.failure == .denied && !store.servers[0].needsReauth && !role.current(in: memory), "denial withdraws known roles without rewriting the login")
        ServerFixture.reset()
        ServerFixture.edit { $0.payload = data }
        session.load(query)
        try await wait { !session.loading }
        let suspended = Task { @MainActor in
            await Task.yield()
            return role.current(in: memory)
        }
        CoreBridge.shared.generation = UUID()
        check(await suspended.value == false, "a retired grant cannot admit a suspended credit selection")
        session.load(.init())
        check(session.page == nil && memory.credits(owner, record.id).isEmpty && !role.current(in: memory) &&
              memory.position(MediaServerOwner.current!, record.id, kind: .movie) == .init() &&
              ServerFixture.edit { $0.requests.count == 1 }, "same-slot replacement invalidates titles, positions, roles and further requests")
        ServerFixture.reset()
        let next = ServerLibrarySession(owner: MediaServerOwner.current!, server: record.id, memory: memory)
        ServerFixture.edit { $0.hold = true }
        next.load(.init())
        try await wait { ServerFixture.edit { $0.held != nil } }
        var late = ServerFixture.edit { $0 }
        store.add(record, token: token)
        late.status = 401
        late.held?.respond(late)
        try await wait { !next.loading }
        check(!store.servers[0].needsReauth && next.page == nil, "retired request may not revoke relinked server")
        ServerFixture.reset()
        let searchSession = ServerLibrarySession(owner: MediaServerOwner.current!, server: record.id, memory: memory)
        ServerFixture.edit { $0.payload = #"{"Items":[{"Id":"1","Name":"Alpha","Type":"Movie","ProviderIds":{"Tmdb":"81"}}],"StartIndex":0,"TotalRecordCount":2}"# }
        searchSession.load(.init(search: "A"))
        try await wait { !searchSession.loading }
        ServerFixture.edit { $0.payload = #"{"Items":[{"Id":"2","Name":"Another","Type":"Movie","ProviderIds":{"Tmdb":"82"}}],"StartIndex":1,"TotalRecordCount":2}"# }
        searchSession.load(.init(offset: 1, search: "A"))
        try await wait { !searchSession.loading }
        check(memory.credits(MediaServerOwner.current!, record.id).count == 2 && searchSession.previousOffset == 0,
              "known roles from earlier search pages remain available without retaining search terms")
        ServerFixture.reset()
        ServerFixture.edit {
            $0.payload = #"{"Items":[{"Id":"2","Name":"Different owner","Type":"Movie","UserId":"other"},{"Id":"3","Name":"Same owner","Type":"Movie","UserId":"user1","ServerId":"machine1","UserData":{"UserId":"user1","ItemId":"3","Played":true}},{"Id":"4","Name":"Foreign server","Type":"Movie","ServerId":"machine2"}]}"#
        }
        var bound = record
        bound.machineId = "machine1"
        store.add(bound, token: token)
        let scoped = ServerLibrarySession(owner: MediaServerOwner.current!, server: record.id, memory: memory)
        scoped.load(.init(kind: .movie))
        try await wait { !scoped.loading }
        check(scoped.page?.rows.map(\.id) == ["3"] && scoped.page?.rows.first?.played == true,
              "client validates explicit account, origin and status against the captured record")
        ServerFixture.reset()
        ServerFixture.edit {
            $0.payload = #"{"Items":[{"Id":"series1","Type":"Series","Name":"Show"}],"StartIndex":192,"TotalRecordCount":193}"#
        }
        scoped.load(.init(kind: .series, offset: 192))
        try await wait { !scoped.loading }
        scoped.remember("series1")
        let reopened = ServerLibrarySession(owner: MediaServerOwner.current!, server: record.id, memory: memory)
        reopened.open()
        try await wait { !reopened.loading }
        check(reopened.query == .init(kind: .series, offset: 192) && reopened.position.anchor == "series1" &&
              reopened.page?.rows.first?.id == "series1", "reopening restores the previous shelf and focus anchor")
        ServerFixture.reset()
        ProfileStore.shared.active?.isOwner = false
        let shared = ServerLibrarySession(owner: MediaServerOwner.current!, server: record.id, memory: memory)
        ServerFixture.edit { $0.payload = data }
        shared.load(query)
        try await wait { !shared.loading }
        check(shared.page?.rows.count == 1 && shared.page?.rows.first?.played == nil &&
              ServerFixture.edit { $0.requests.first?.url?.query?.contains("EnableUserData=false") == true },
              "shared adult may browse without private watch flags")
        ProfileStore.shared.active?.isKids = true
        shared.load(query)
        check(shared.page == nil && ServerFixture.edit { $0.requests.count == 1 }, "no library visible or fetched for kids")
        ProfileStore.shared.active?.isOwner = true
        ProfileStore.shared.active?.isKids = false
        for kind in [MediaServerKind.plex, .emby] {
            var other = record
            other.kind = kind
            other.id = UUID()
            store.add(other, token: token)
            ServerFixture.reset()
            ServerFixture.edit {
                $0.payload = kind == .plex ? #"{"MediaContainer":{"Metadata":[],"offset":4,"totalSize":4}}"# : #"{"Items":[],"StartIndex":4}"#
            }
            let view = ServerLibrarySession(owner: MediaServerOwner.current!, server: other.id, memory: memory)
            view.load(.init(kind: .series, offset: 4, search: "Show"))
            try await wait { !view.loading }
            let req = ServerFixture.edit { $0.requests.first! }
            check(req.url?.absoluteString.contains(token) == false && view.page?.rows.isEmpty == true &&
                  (kind == .plex ? (req.url?.path == "/home/search" && req.value(forHTTPHeaderField: "X-Plex-Token") == token &&
                                   req.value(forHTTPHeaderField: "X-Plex-Container-Start") == "4") :
                     (req.url?.path == "/home/Items" && req.value(forHTTPHeaderField: "X-Emby-Token") == token &&
                      req.url?.query?.contains("IncludeItemTypes=Series") == true)),
                  "\(kind) search retains the exact route, auth and scope")
        }
        ServerFixture.reset()
        store.add(record, token: token)
    }
}
#endif
