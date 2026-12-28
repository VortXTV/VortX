// Offline renderer for the actual shared row, using the same signatures as the platform view checks.
import SwiftUI

@main @MainActor
enum LiveGuideRenderingTests {
    static func alternativeChannels() {
        let first = "https://a.invalid/secret/manifest.json"
        let second = "https://b.invalid/secret/manifest.json"
        func meta(_ id: String, _ name: String = "News", type: String = "tv") -> CoreMeta {
            let data = """
            {"id":"\(id)","type":"\(type)","name":"\(name)"}
            """
            return try! JSONDecoder().decode(CoreMeta.self, from: Data(data.utf8))
        }
        func row(_ base: String, _ items: [CoreMeta], group: String = "all") -> CoreBoardRow {
            .init(id: "\(base)|tv|\(group)", title: "General", type: "tv", items: items, engineIndex: 0)
        }
        func installed(_ base: String, name: String = "List", groups: [String] = ["all"]) -> CoreDescriptor {
            .init(manifest: .init(name: name, catalogs: groups.map { .init(type: "tv", id: $0) }), transportUrl: base)
        }
        let rows = [row(first, [meta("1"), meta("2"), meta("3", type: "sports"), meta("", "Missing")]),
                    row(second, [meta("1"), meta("4", "World")])]
        let board = LiveStationBoard(rows)
        let a = board.channels[0], b = board.channels[1], c = board.channels[4], d = board.channels[5]
        let addons = [installed(first), installed(second)]
        func directory(_ source: LiveStationBoard, _ roster: [CoreDescriptor]) -> LiveAlternativeDirectory {
            LiveAlternativeDirectory(board: source, installed: roster, hidden: [], disabled: [])
        }
        let all = directory(board, addons)
        let agenda = LiveAlternativeDirectory(board: board, installed: addons, hidden: [], disabled: [], includeEvents: true)
        precondition(agenda.entries.map(\.id) == [a.key, b.key, board.channels[2].key, c.key, d.key])
        let removed = LiveAlternativeDirectory(board: board, installed: addons, hidden: [rows[0].id],
            disabled: [ProfileAddonPreferencesPolicy.identity(second)], includeEvents: true)
        precondition(removed.entries.isEmpty && removed.groups.isEmpty)
        precondition(agenda.groups == board.groupKeys)
        print("PASS  agenda admits events without widening backups and rejects pending visibility edits")
        precondition(all.entries.map(\.id) == [a.key, b.key, c.key, d.key])
        precondition(Set(all.entries.map(\.detail)).count == 4)
        precondition(all.search("  wOrLd ", excluding: a.key).map(\.id) == [d.key])
        precondition(all.search("NEWS", excluding: a.key).map(\.id) == [b.key, c.key])
        precondition(all.entries.allSatisfy { !$0.detail.contains("secret") && !$0.detail.contains("invalid") })
        let same = LiveAlternativeList(directory: all, primary: a, current: a, saved: [])!
        precondition(same.choices.isEmpty)
        let chosen = LiveAlternativeList(directory: all, primary: a, current: a, saved: [c.key, b.key])!
        precondition(chosen.choices.map(\.id) == [c.key, b.key])
        let backup = LiveAlternativeList(directory: all, primary: a, current: c, saved: [c.key, b.key])!
        precondition(backup.choices.map(\.id) == [a.key, b.key])
        precondition(LiveAlternativeList(directory: all, primary: a, current: c, saved: [b.key]) == nil)
        precondition(LiveAlternativeList(directory: all, primary: a, current: a, saved: [b.key, b.key]) == nil)
        precondition(LiveAlternativeList(directory: all, primary: a, current: a, saved: [a.key]) == nil)
        print("PASS  no name inference, overlapping IDs stay provider-bound and the original station comes first")
        let duplicate = LiveStationBoard([row(first, [meta("1"), meta("1", "Conflicting"), meta("2")])])
        precondition(directory(duplicate, addons).entries.map(\.id) == [b.key])
        func source(_ base: String, _ resources: String) -> CoreDescriptor {
            var value = installed(base)
            value.manifest.resources = try! JSONDecoder().decode([CoreManifestResource].self, from: Data(resources.utf8))
            return value
        }
        let catalogueOnly = source(first, #"["meta"]"#)
        let streamOnly = source(second, #"["stream"]"#)
        guard directory(board, [catalogueOnly, streamOnly]).entries.isEmpty else {
            print("FAIL  a catalogue without a provider-bound metadata and stream path was offered as an alternative")
            exit(1)
        }
        var wrongType = installed(first)
        wrongType.manifest.types = ["movie"]
        var differentIDs = installed(first)
        differentIDs.manifest.idPrefixes = ["other:"]
        for invalid in [
            wrongType, differentIDs,
            source(first, #"["meta",{"name":"stream","types":["movie"]}]"#),
            source(first, #"["stream",{"name":"meta","types":["movie"]}]"#),
            source(first, #"["meta",{"name":"stream","types":"tv"}]"#),
            source(first, #"["meta",{"name":"stream","idPrefixes":["other:"]}]"#)
        ] {
            guard directory(board, [invalid]).entries.isEmpty else {
                print("FAIL  ineligible metadata or stream types and ID prefixes must reject a station")
                exit(1)
            }
        }
        let scoped = source(first, #"["meta",{"name":"stream","types":["tv"],"idPrefixes":["2"]}]"#)
        precondition(directory(board, [scoped]).entries.map(\.id) == [b.key])
        print("PASS  both resources admit the exact station type and ID before a manual switch")
        let canonical = LiveStationBoard([row(first, [meta("caf\u{e9}"), meta("cafe\u{301}")])])
        guard directory(canonical, addons).entries.isEmpty else {
            print("FAIL  a single provider cannot distinguish canonically equivalent station IDs in the source picker")
            exit(1)
        }
        let aliases = LiveStationBoard([row(first, [meta("2")]), row(first, [meta("2")], group: "other")])
        precondition(directory(aliases, [installed(first, groups: ["all", "other"])]).entries.count == 1)
        precondition(directory(board, addons + [installed(first)]).entries.map(\.id) == [c.key, d.key])
        precondition(directory(board, [installed(first, groups: ["all", "all"])]).entries.isEmpty)
        precondition(directory(board, [installed(first, groups: ["removed"])]).entries.isEmpty)
        let disabled = LiveAlternativeDirectory(board: board, installed: addons, hidden: [],
                                                 disabled: [ProfileAddonPreferencesPolicy.identity(second)])
        let hidden = LiveAlternativeDirectory(board: board, installed: addons, hidden: [rows[1].id], disabled: [])
        precondition(hidden.entries.map(\.id) == [a.key, b.key] && disabled.entries.map(\.id) == [a.key, b.key])
        var layout = LiveChannelLayout()
        layout.toggleGroup(board.rows[1].id)
        let restricted = directory(board.applying([LiveGuideChannel.digest(second): layout]), addons)
        let partial = LiveAlternativeList(directory: restricted, primary: a, current: a, saved: [c.key, b.key])!
        precondition(partial.choices.map(\.id) == [b.key])
        precondition(!partial.permitsEdit([c.key, d.key]) && partial.permitsEdit([c.key]) && partial.permitsEdit([]))
        let replacement = second + "?reconnected"
        let reconfigured = directory(LiveStationBoard([rows[0], row(replacement, [meta("1")])]),
                                     [installed(first), installed(replacement)])
        precondition(LiveAlternativeList(directory: reconfigured, primary: a, current: a, saved: [c.key])!.choices.isEmpty)
        print("PASS  duplicate records, retired groups, disabled lists and replaced credentials cannot supply a backup")
        var leaves = 0
        var result: LiveStationRoute?
        func choose(_ list: LiveAlternativeList, key: String, fresh: () -> LiveAlternativeList?) -> Bool {
            list.open(key, current: fresh, leave: { leaves += 1 }, select: { result = $0 })
        }
        precondition(!choose(chosen, key: c.key) { nil } && !choose(chosen, key: c.key) { partial })
        precondition(!choose(chosen, key: d.key) { chosen } && !choose(chosen, key: b.key) { same })
        precondition(leaves == 0 && result == nil)
        precondition(!choose(chosen, key: c.key) { leaves == 0 ? chosen : nil })
        precondition(leaves == 1 && result == nil)
        precondition(choose(chosen, key: c.key) { chosen })
        precondition(leaves == 2 && result?.channel == c && result?.primary == a)
        precondition(choose(backup, key: a.key) { backup })
        precondition(leaves == 3 && result?.channel == a && result?.primary == nil)
        print("PASS  stale clicks and revocation during teardown cannot select a station, explicit switches return to primary")
    }

    static func channelManagement() {
        func meta(_ id: String, _ name: String, _ number: Int) -> CoreMeta {
            let data = """
            {"id":"\(id)","type":"tv","name":"\(name)","channelNumber":\(number)}
            """
            return try! JSONDecoder().decode(CoreMeta.self, from: Data(data.utf8))
        }
        let first = "https://a.invalid/private/manifest.json"
        let other = "https://b.invalid/private/manifest.json"
        let playlist = LiveGuideChannel.digest(first)
        let a = meta("1", "Alpha", 101), b = meta("2", "Bravo", 102), c = meta("3", "Charlie", 103)
        let d = meta("4", "Delta", 104), e = meta("2", "Other Bravo", 702)
        func row(_ base: String, _ title: String, _ items: [CoreMeta], _ index: Int) -> CoreBoardRow {
            CoreBoardRow(id: "\(base)|tv|\(index)", title: title, type: "tv", items: items, engineIndex: index)
        }
        let composed = meta("caf\u{e9}", "First", 151)
        let decomposed = meta("cafe\u{301}", "Second", 152)
        let distinct = [row(first, "Sport", [composed], 0), row(first, "General", [decomposed], 1)]
        let both = LiveStationBoard(distinct)
        precondition(composed.id == decomposed.id && !composed.id.utf8.elementsEqual(decomposed.id.utf8))
        precondition(both.channels.count == 2 && both.channels[0].key != both.channels[1].key)
        let identifiers = both.channels.map(\.key)
        let distinctEditor = LiveStationCatalogue.Playlist(id: playlist, name: "Test", groups: both.rows, declared: [])
        let kinds = LiveGuideChannel.eventKinds(from: distinct, channels: both.channels)
        var hideFirst = LiveChannelLayout()
        hideFirst.toggleGroup(both.rows[0].id)
        let secondOnly = both.applying([playlist: hideFirst])
        let keypad = LiveChannelNumbers.lineup(both.channels).restricted(to: secondOnly.channels)
        guard both.rows.flatMap({ $0.items.map(\.id) }) == identifiers,
              distinctEditor.entries(groups: false, layout: hideFirst, query: "").map(\.id) == identifiers,
              secondOnly.channels.map(\.key) == [identifiers[1]],
              secondOnly.byKey[identifiers[0]] == nil, keypad.byNumber[151] == nil,
              keypad.byNumber[152]?.key == identifiers[1],
              kinds[identifiers[0]] == .event, kinds[identifiers[1]] == nil else {
            print("FAIL  canonically equivalent station IDs merged rail membership, shortcuts or sports evidence")
            exit(1)
        }
        print("PASS  byte-distinct station IDs retain separate groups, editor slots, numbers and sports evidence")
        let source = [row(first, "Sport", [b, c, a, b], 0), row(other, "Other", [e], 1),
                      row(first, "Arena", [c, d], 2)]
        let raw = LiveStationBoard(source)
        precondition(raw.applying([:]).channels == LiveGuideChannel.channels(from: source))
        precondition(raw.rows.first?.items.count == 3 && raw.byKey["tv|2"] == nil)
        precondition(raw.sourcesAvailable(in: [first, other]))
        precondition(!raw.sourcesAvailable(in: [first, first]))
        precondition(!raw.sourcesAvailable(in: [first, other + "?replacement"]))
        let bravo = raw.channels[0], charlie = raw.channels[1], alpha = raw.channels[2], foreign = raw.channels[3]
        let delta = raw.channels[4]
        do {
            var named = LiveChannelLayout()
            named.setName("Top station", for: alpha.key)
            named.setName("Stadium", for: raw.rows[0].id)
            named.setNumber(1508, for: alpha.key)
            named.prefix = "Bra"
            var groups = LiveStationGroups()
            let picked = LiveStationGroups.Group(name: "My stations", members: [foreign.key, alpha.key, delta.key])
            let followed = LiveStationGroups.Group(name: "Match day", following: raw.rows[0].id)
            groups.items = [picked, followed]
            groups.home = picked.id
            groups.favouriteOrder = [alpha.key, foreign.key]
            let visible = raw.applying([playlist: named], groups: groups)
            let customAlpha = visible.byKey[alpha.key]!.channel
            precondition(customAlpha.guideName == "Top station" && customAlpha.name == "Alpha" &&
                         customAlpha.id == alpha.id && customAlpha.addonBase == alpha.addonBase &&
                         customAlpha.legacyKey == alpha.legacyKey && customAlpha.providerNumbers == alpha.providerNumbers &&
                         LiveGuidePolicy.metaURL(for: customAlpha) == LiveGuidePolicy.metaURL(for: alpha))
            precondition(visible.byKey[bravo.key]?.name == "vo" && visible.byKey[foreign.key]?.name == "Other Bravo")
            precondition(visible.rows.map(\.title) == ["My stations", "Match day", "Stadium", "Other", "Arena"])
            precondition(visible.rows[1].items.map(\.id) == [bravo.key, charlie.key, alpha.key])
            precondition(visible.homeRow?.items.map(\.id) == picked.members && visible.channels.map(\.key) == raw.channels.map(\.key))
            precondition(visible.favourites([foreign.key, bravo.key, alpha.key]).map(\.id) == [alpha.key, foreign.key, bravo.key])
            precondition(visible.saved([alpha.key, bravo.key]).map(\.name) == ["Top station", "vo"])
            precondition(visible.search("top station").map(\.id) == [alpha.key])
            precondition(visible.search("1508").map(\.id) == [alpha.key])
            precondition(visible.search("my stations").map(\.id) == picked.members)
            precondition(visible.search("secret").isEmpty)
            let allowed = visible.searchableKeys { source, group, type in
                source == first && group == raw.rows[0].id && type == "tv"
            }
            precondition(visible.search("my stations", allowed: allowed).map(\.id) == [alpha.key])
            precondition(visible.search("top station", allowed: []).isEmpty)
            precondition(visible.search("1508", allowed: allowed).map(\.id) == [alpha.key])
            precondition(visible.search("other", allowed: allowed).isEmpty)
            print("PASS  global Search intersects user groups and names with the installed search audience")
            let foundAlias = LiveGuideDiscovery(channels: visible.channels, events: [:], schedules: [:],
                                                 sportsOnly: false, query: "top station", now: Date())
            precondition(foundAlias.stations == [customAlpha])
            precondition(visible.channelSteps(for: customAlpha)?.current.key == alpha.key)
            print("PASS  custom groups, Home, favourites, names, search, recents, EPG routes and station steps use exact keys")
            let editor = LiveStationCatalogue.Playlist(id: playlist, name: "Work",
                groups: raw.rows.filter { $0.playlist == playlist }, declared: [])
            let opened = LiveStationCatalogue(complete: raw, visible: visible, layouts: [playlist: named], revision: UUID())
            let renamed = editor.entries(groups: false, layout: named, query: "1508")
            precondition(renamed.map(\.name) == ["Top station"] && renamed.first?.original == "Alpha")
            precondition(editor.entries(groups: true, layout: named, query: "Stadium").map(\.original) == ["Sport"])
            let inventory = editor.entries(groups: false, layout: named, query: "")
            precondition(editor.matching(inventory, layout: named, query: "1508").map(\.name) == ["Top station"])
            let preview = editor.preview(inventory, layout: named, prefix: "brA")
            precondition(preview.map(\.name) == ["vo"] && preview.map(\.original) == ["Bravo"])
            var concealed = named
            concealed.toggleChannel(bravo.key)
            precondition(editor.preview(inventory, layout: concealed, prefix: "Bra").isEmpty &&
                         editor.preview(inventory, layout: named, prefix: "Alp").isEmpty)
            print("PASS  cached prefix previews omit hidden and renamed stations and use the same rules as Save")
            var clash = named
            clash.setNumber(702, for: alpha.key)
            precondition(!editor.permits(clash, in: opened))
            clash.setNumber(2014, for: alpha.key)
            precondition(editor.permits(clash, in: opened))
            var reserved = LiveChannelLayout()
            reserved.setNumber(2014, for: foreign.key)
            let secondOpened = LiveStationCatalogue(complete: raw, visible: visible,
                layouts: [playlist: named, LiveGuideChannel.digest(other): reserved], revision: UUID())
            precondition(!editor.permits(clash, in: secondOpened))
            precondition(LiveStationGroups.replacingVisible([alpha.key, foreign.key, delta.key],
                visible: [alpha.key, delta.key], with: [delta.key, alpha.key]) == [delta.key, foreign.key, alpha.key])
            let hiddenProvider = raw.applying([playlist: named], groups: groups, unavailable: [raw.rows[0].id, raw.rows[1].id])
            precondition(hiddenProvider.homeRow?.items.map(\.id) == [delta.key] &&
                         hiddenProvider.search("Top station").isEmpty && hiddenProvider.search("Other Bravo").isEmpty)
            print("PASS  editor checks other playlists and provider claims, preserving unavailable picks and retired rails")
            named.toggleGroup(raw.rows[0].id)
            named.toggleChannel(delta.key)
            let limited = raw.applying([playlist: named], groups: groups)
            precondition(limited.rows.first?.id == picked.id && !limited.rows.contains { $0.id == followed.id })
            precondition(limited.homeRow?.items.map(\.id) == [foreign.key] && limited.search("Top station").isEmpty)
            precondition(limited.search("Stadium").isEmpty && limited.favourites([alpha.key, delta.key]).isEmpty)
            precondition(limited.hiddenKeys.contains(alpha.key) && limited.saved([alpha.key, bravo.key]).isEmpty)
            var laterGroups = groups
            laterGroups.home = followed.id
            let updated = LiveStationBoard([row(first, "New title", [c, d], 0)])
            let now = updated.applying([:], groups: laterGroups)
            precondition(now.homeRow?.items.map(\.id) == [charlie.key, delta.key] &&
                         now.rows.first?.items.map(\.id) == [delta.key])
            let missingSource = LiveStationBoard([row(other, "Other", [e], 1)]).applying([:], groups: laterGroups)
            precondition(missingSource.homeRow == nil && missingSource.rows.first?.items.map(\.id) == [foreign.key])
            print("PASS  follows survive provider renames, picks stay stable, hidden and missing stations never reappear")
        }
        var rules = LiveChannelLayout()
        rules.groupOrder = .ascending
        rules.channelOrder = .descending
        let ordered = raw.applying([playlist: rules])
        precondition(ordered.rows.map(\.title) == ["Arena", "Other", "Sport"])
        precondition(ordered.channels == [delta, charlie, foreign, bravo, alpha])
        precondition(ordered.rows.last?.items.map(\.name) == ["Charlie", "Bravo", "Alpha"])
        var custom = rules
        custom.moveFirst(raw.rows[0].id, groups: true)
        custom.moveFirst(alpha.key, groups: false)
        let manual = raw.applying([playlist: custom])
        precondition(manual.rows.map(\.title) == ["Sport", "Other", "Arena"])
        precondition(manual.channels == [alpha, charlie, bravo, foreign, delta])
        custom.groupOrder = .playlist
        custom.channelOrder = .playlist
        precondition(raw.applying([playlist: custom]).channels == raw.channels)
        print("PASS  individual groups and channels can move to the front and return to source order")
        rules.toggleChannel(bravo.key)
        rules.toggleGroup(raw.rows[2].id)
        let board = raw.applying([playlist: rules])
        precondition(board.channels == [foreign, charlie, alpha] && board.rows.map(\.title) == ["Other", "Sport"])
        precondition(board.saved([bravo.key, delta.key, "tv|2", charlie.key, alpha.key]).map(\.channel) == [charlie, alpha])
        precondition(board.hiddenKeys.isSuperset(of: [bravo.key, "tv|2", delta.key, "tv|4"]))
        precondition(!board.hiddenKeys.contains(charlie.key) && !board.hiddenKeys.contains(foreign.key))
        precondition(board.byKey["tv|2"] == nil && board.byKey[foreign.key]?.channel.legacyKey == nil)
        let lineup = LiveChannelNumbers.lineup(board.channels)
        precondition(lineup.byNumber[102] == nil && lineup.byNumber[104] == nil && lineup.byNumber[702] == foreign)
        let events = LiveGuideDiscovery(channels: board.channels, events: [:], schedules: [:],
                                        sportsOnly: false, query: "Delta", now: Date())
        precondition(events.isEmpty)
        let catalogue = LiveStationCatalogue(complete: raw, visible: board, layouts: [playlist: rules], revision: UUID())
        precondition(!catalogue.allowsReminder(bravo.key) && !catalogue.allowsReminder("station.absent"))
        precondition(catalogue.allowsReminder(charlie.key) && catalogue.allowsReminder(foreign.key))
        let missing = LiveStationBoard([row(other, "Other", [e], 1)])
        let installed = CoreDescriptor(manifest: .init(name: "Test", catalogs: [.init(type: "tv", id: "0")]),
                                       transportUrl: first)
        let eligible = missing.layoutSources(in: [installed])
        let dormant = catalogue.layouts.filter { eligible.contains($0.key) }
        let waiting = LiveStationCatalogue(complete: missing, visible: missing.applying(dormant), layouts: dormant, revision: UUID())
        precondition(!waiting.allowsReminder(bravo.key) && !waiting.allowsReminder(delta.key) && waiting.allowsReminder(foreign.key))
        var orderOnly = LiveChannelLayout()
        orderOnly.channelOrder = .ascending
        orderOnly.moveFirst(raw.rows[0].id, groups: true)
        let sorted = LiveStationCatalogue(complete: missing, visible: missing, layouts: [playlist: orderOnly], revision: UUID())
        guard sorted.allowsReminder(bravo.key) else {
            print("FAIL  a sort choice suppressed the unavailable reminder")
            exit(1)
        }
        print("PASS  order-only edits preserve the unavailable reminder fallback")
        print("PASS  empty or loading playlists keep hidden channel and group reminders dormant")
        print("PASS  group and station filters protect rails, aliases, discovery, reminders, shortcuts and saved rows")
        var steps = LiveChannelLayout()
        steps.toggleChannel(charlie.key)
        let before = LiveGuidePolicy.channelSteps(in: raw.channels, type: "tv", id: "1")!
        let after = raw.applying([playlist: steps])
        precondition(!before.permits(charlie, in: after.channels))
        let next = LiveGuidePolicy.channelSteps(in: after.channels, type: "tv", id: "1", includingSingle: true)!
        precondition(next.previous == nil && next.next == nil)
        steps.toggleChannel(bravo.key)
        steps.toggleChannel(delta.key)
        let final = raw.applying([playlist: steps])
        precondition(final.channelSteps(for: alpha)?.next == nil)
        print("PASS  player steps skip hidden stations, reject stale selections and retain provider ambiguity")
        rules.setHideNew(true, current: [raw.rows[0].id, raw.rows[2].id])
        let incoming = LiveStationBoard(source + [row(first, "New", [meta("5", "Echo", 105)], 3)])
        let nextBoard = incoming.applying([playlist: rules])
        precondition(nextBoard.channels == board.channels)
        rules.toggleGroup(raw.rows[0].id)
        let allHidden = incoming.applying([playlist: rules])
        precondition(allHidden.channels == [foreign] && allHidden.rows.count == 1)
        precondition(incoming.applying([:]).channels.count == 6)
        print("PASS  the complete editor inventory survives new groups, all hidden and reset")
        let editor = LiveStationCatalogue.Playlist(id: playlist, name: "Test", groups: raw.rows.filter { $0.playlist == playlist },
                                                   declared: ["rail." + LiveGuideChannel.digest("yet to load")])
        let all = editor.entries(groups: false, layout: rules, query: "")
        precondition(all.map(\.id) == [delta.key, charlie.key, bravo.key, alpha.key])
        precondition(all.allSatisfy(\.hiddenByGroup))
        precondition(editor.entries(groups: false, layout: rules, query: "  braVo ").map(\.id) == [bravo.key])
        precondition(editor.entries(groups: true, layout: rules, query: "").map(\.name) == ["Arena", "Sport"])
        precondition(editor.known.count == 3)
        precondition(LiveStationIndex.sameRows(source, source))
        var changedSource = source
        changedSource[0] = row(first, "Sport", [c, b, a, b], 0)
        precondition(!LiveStationIndex.sameRows(source, changedSource))
        let changedPlaylist = LiveStationCatalogue.Playlist(id: playlist, name: "Test",
            groups: LiveStationBoard(changedSource).rows.filter { $0.playlist == playlist }, declared: editor.known)
        precondition(editor.matches(editor) && !editor.matches(changedPlaylist))
        let shared = LiveStationBoard([row(first, "Sport", [a], 0), row(first, "General", [a], 1)])
        var hideSport = LiveChannelLayout()
        hideSport.toggleGroup(shared.rows[0].id)
        let general = shared.applying([playlist: hideSport])
        let hints = LiveGuideChannel.eventKinds(from: [row(first, "Sport", [a], 0), row(first, "General", [a], 1)],
                                                channels: general.channels, visibleGroups: general.groupKeys)
        precondition(general.channels.count == 1 && hints[alpha.key] == nil)
        let aliases = LiveStationBoard([row(first, "Sport", [meta("1", "Private alias", 101)], 0),
                                        row(first, "General", [a], 1)])
        let visibleAliases = aliases.applying([playlist: hideSport])
        let shortcuts = LiveChannelNumbers.lineup(aliases.channels).restricted(to: visibleAliases.channels)
        let visibleName = visibleAliases.channels.first?.name
        guard visibleName == "Alpha", shortcuts.byNumber[101]?.name == "Alpha" else {
            print("FAIL  a hidden rail supplied the guide or numeric preview title")
            exit(1)
        }
        let aliasEditor = LiveStationCatalogue.Playlist(id: playlist, name: "Test", groups: aliases.rows, declared: [])
        let found = aliasEditor.entries(groups: false, layout: hideSport, query: "Alpha")
        guard found.map(\.id) == [alpha.key], found.first?.name == visibleName,
              found.first?.hiddenByGroup == false,
              aliasEditor.entries(groups: false, layout: hideSport, query: "Private alias").isEmpty else {
            print("FAIL  the editor could not find the guide's visible alias after hiding its first group")
            exit(1)
        }
        var reordered = LiveChannelLayout()
        reordered.moveFirst(aliases.rows[1].id, groups: true)
        precondition(aliasEditor.entries(groups: false, layout: reordered, query: "").map(\.name) == ["Alpha"])
        var hiddenAliases = hideSport
        hiddenAliases.toggleGroup(aliases.rows[1].id)
        let fallback = aliasEditor.entries(groups: false, layout: hiddenAliases, query: "Private alias")
        precondition(fallback.map(\.id) == [alpha.key] && fallback.first?.hiddenByGroup == true)
        print("PASS  editor title and search follow visible group order, with a fallback for fully hidden stations")
        let reminders = LiveStationCatalogue(complete: aliases, visible: visibleAliases,
                                              layouts: [playlist: hideSport], revision: UUID())
        let saved = LiveReminder(channelKey: alpha.key, channelName: "Private alias", title: "Test",
                                 start: Date(), end: Date().addingTimeInterval(3600))
        precondition(reminders.reminderName(saved) == "Alpha" && saved.channelName == "Private alias")
        precondition(waiting.reminderName(saved) == nil && sorted.reminderName(saved) == "Private alias")
        print("PASS  reminder presentation follows the visible alias without replacing the saved action target")
        print("PASS  guide and keypad use the first visible alias and retain provider numbering")
        let hiddenLabel = LiveChannelEntryLabel(name: "Tennis", hidden: true, hiddenByGroup: false)
        let shownLabel = LiveChannelEntryLabel(name: "Tennis", hidden: false, hiddenByGroup: false)
        func labelImage(_ label: LiveChannelEntryLabel) -> CGImage {
            let image = ImageRenderer(content: label.frame(width: 300).background(.black).foregroundStyle(.white))
            return image.cgImage!
        }
        let shownImage = labelImage(shownLabel), hiddenImage = labelImage(hiddenLabel)
        precondition(shownImage.height >= 44 && hiddenImage.width == shownImage.width &&
                     !CFEqual(shownImage.dataProvider!.data!, hiddenImage.dataProvider!.data!))
        print("PASS  editor status repaints, hidden event categories do not affect other groups")
        print("PASS  the manager searches hidden listings, keeps source identity and accounts for delayed groups")
        let many = (0..<10_000).map { meta("id\($0)", "Station \($0)", $0 + 1) }
        let start = Date()
        let large = LiveStationBoard([row(first, "Ten thousand", many, 10)])
        let built = Date()
        var largeRules = LiveChannelLayout()
        for channel in large.channels.prefix(1_000) { largeRules.toggleChannel(channel.key) }
        largeRules.channelOrder = .descending
        let visible = large.applying([playlist: largeRules])
        precondition(visible.channels.count == 9_000 && visible.byKey.count == 18_000)
        let followedRows = (0..<LiveStationGroups.groupLimit).map {
            LiveStationGroups.Group(name: "Follow \($0)", following: large.rows[0].id)
        }
        let linked = visible.customRows(.init(items: followedRows))
        precondition(linked.count == 64 && linked.first?.items.count == 9_000 &&
            linked.first!.items.withUnsafeBufferPointer { first in
                linked.last!.items.withUnsafeBufferPointer { first.baseAddress == $0.baseAddress }
            })
        print("PASS  linked groups share their 9,000 visible listings instead of copying the full guide per group")
        let largeSource = CoreDescriptor(manifest: .init(name: "Test", catalogs: [.init(type: "tv", id: "10")]),
                                         transportUrl: first)
        let picker = LiveAlternativeDirectory(board: visible, installed: [largeSource], hidden: [], disabled: [])
        precondition(picker.entries.count == 9_000 &&
            picker.search("Station 9999", excluding: visible.channels.last!.key).map(\.channel.name) == ["Station 9999"])
        print("PASS  alternative search uses one visible entry per station across a 10,000 station list")
        print("PASS  10,000 stations, 1,000 hidden. Inventory \(Int(built.timeIntervalSince(start) * 1000)) ms, filter and order \(Int(Date().timeIntervalSince(built) * 1000)) ms")
    }

    static func main() {
        channelManagement()
        alternativeChannels()
        let viewer = UUID()
        func visible(_ kids: Bool?, picker: Bool = false, id: UUID? = nil) -> Bool {
            LiveStationAccess.allowsGuide(active: viewer, kids: kids, needsPicker: picker, registered: (id ?? viewer).uuidString)
        }
        precondition(visible(false) && !visible(true) && !visible(nil) && !visible(false, picker: true) &&
                     !visible(false, id: UUID()) &&
                     !LiveStationAccess.allowsGuide(active: nil, kids: false, needsPicker: false, registered: nil))
        print("PASS  same-viewer children and picker transitions revoke guide and reminder access")

        func preview(_ hints: String = "null", top: String = "null", genres: [String] = []) -> CoreMeta {
            let links = genres.map { #"{"category":"Genres","name":"\#($0)"}"# }.joined(separator: ",")
            let data = """
            {"id":"1","type":"tv","name":"One","links":[\(links)],"behaviorHints":\(hints),"hasScheduledVideos":\(top)}
            """
            return try! JSONDecoder().decode(CoreMeta.self, from: Data(data.utf8))
        }
        let meta = preview()
        let tagged = preview(genres: ["Deportes"])
        let mixed = preview(genres: ["Sports", "News"])
        let rows = [
            CoreBoardRow(id: "https://a.invalid/manifest.json|tv|all", title: "Channels",
                         type: "tv", items: [meta], engineIndex: 0),
            CoreBoardRow(id: "https://b.invalid/manifest.json|tv|all", title: "Channels",
                         type: "tv", items: [tagged], engineIndex: 1),
            CoreBoardRow(id: "https://c.invalid/manifest.json|tv|cup", title: "Sport",
                         type: "tv", items: [meta], engineIndex: 2),
            CoreBoardRow(id: "https://d.invalid/manifest.json|tv|mixed", title: "Sport",
                         type: "tv", items: [mixed], engineIndex: 3)
        ]
        let channels = LiveGuideChannel.channels(from: rows)
        let evidence = LiveGuideChannel.eventKinds(from: rows, channels: channels)
        precondition(evidence == [channels[1].stationKey: .event, channels[2].stationKey: .event,
                                  channels[3].stationKey: .bulletin])
        print("PASS  catalogue rail and genre evidence stay with their exact providers")

        for unknown in ["{}", "false", "null", #"{"hasScheduledVideos":null}"#, #"{"hasScheduledVideos":"false"}"#,
                        #"{"hasScheduledVideos":0}"#, #"{"hasScheduledVideos":true}"#] {
            precondition(preview(unknown).behaviorHints?.hasScheduledVideos != false)
        }
        let disabled = preview(#"{"hasScheduledVideos":false,"featuredVideoId":[]}"#)
        let duplicate = CoreBoardRow(id: "https://a.invalid/manifest.json|tv|other", title: "Another rail",
                                     type: "tv", items: [disabled], engineIndex: 4)
        let updated = rows + [duplicate]
        precondition(LiveGuideChannel.disabledSchedules(in: updated) == [channels[0].stationKey])
        precondition(LiveGuideChannel.channels(from: updated) == channels)
        print("PASS  real preview decoding accepts only boolean false, keeps exact station identity and other providers")

        let channel = channels[0]
        var failures = 0
        func verify(_ test: Bool, _ message: String) {
            if !test { print("FAIL  \(message)"); failures += 1 }
        }
        let allow = #"{"hasScheduledVideos":true}"#, veto = #"{"hasScheduledVideos":false}"#
        func selected(_ top: String, _ nested: String) -> CoreMetaItem? {
            let data = """
            {"id":"1","type":"tv","name":"One","hasScheduledVideos":\(top),"behaviorHints":\(nested),
             "videos":[{"id":"1","title":"Tennis","released":"2027-01-15T08:00:00Z"},
                       {"id":"2","title":"Football","released":"2027-01-15T09:00:00Z"}]}
            """
            return try? JSONDecoder().decode(CoreMetaItem.self, from: Data(data.utf8))
        }
        let request = CoreMetaDetails.Request(base: channel.addonBase, path: .init(type: channel.type, id: channel.id, resource: "meta"))
        for (top, nested, declined) in [
            ("false", "null", true), ("false", allow, true), ("true", veto, true), ("null", veto, true),
            ("true", allow, false), ("null", "null", false), (#""false""#, allow, false), ("0", "null", false),
            (veto, allow, false), ("false", "false", true), ("true", #"{"hasScheduledVideos":"false"}"#, false)
        ] {
            let flags = "\(top) and \(nested)"
            let item = preview(nested, top: top)
            for pages in [[preview(allow, top: "true"), item], [item, preview(allow, top: "true")]] {
                // The bridge flattens ready pages into one row before station deduplication.
                let combined = [CoreBoardRow(id: rows[0].id, title: rows[0].title, type: "tv",
                                             items: pages, engineIndex: 0)] + rows.dropFirst()
                let blocked = LiveGuideChannel.disabledSchedules(in: combined)
                verify(blocked == (declined ? [channel.stationKey] : []) &&
                       LiveGuideChannel.disabledSchedules(in: combined, matching: channel) == blocked &&
                       LiveGuideChannel.disabledSchedules(in: combined, matching: channels[1]).isEmpty &&
                       LiveGuideChannel.channels(from: combined) == channels, "preview page precedence for \(flags)")
            }
            guard let meta = selected(top, nested) else { verify(false, "selected metadata retained for \(flags)"); continue }
            CoreBridge.guideFixture = .init(metaItems: [.init(request: request, content: .init(ready: meta))])
            let captured = LiveProgrammeSchedule.capture(type: channel.type, id: channel.id, origin: .init(engineBase: channel.addonBase))
            verify(declined ? captured == nil : captured?.rows.count == 2, "selected source restart for \(flags)")
            let strip = EPGSchedule(meta: meta)
            verify((strip != nil) == (nested == allow && !declined), "now and next honours opt-out for \(flags)")
        }
        CoreBridge.guideFixture = nil
        verify(!selected("true", allow)!.hasSamePresentation(as: selected("false", allow)!),
               "a changed opt-out must publish updated source metadata")
        guard failures == 0 else { exit(1) }
        print("PASS  both hint locations gate duplicate pages, current metadata, now and next, and real schedule capture")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let model = LiveGuideModel(current: { true }, read: { _ in fatalError("Rendering must never read the network") })
        func render(_ size: LiveGuideDensity, title: String = "Tennis", scale: CGFloat = 1) -> CGImage {
            let show = LiveGuideProgramme(id: "1", title: title, start: now, end: now.addingTimeInterval(3600), overview: nil)
            let view = LiveGuideRow(channel: channel, number: 101, isFavourite: true, reminders: [], model: model,
                schedule: .loaded([show]), window: LiveGuidePolicy.window(now: now, hours: 2),
                pointsPerMinute: 3, trackWidth: 360, now: now,
                metrics: LiveGuideMetrics(density: size, textScale: scale),
                onOpen: { _ in fatalError("Opened during render") }, onPreview: { _ in fatalError("Preview during render") })
            let renderer = ImageRenderer(content: view.background(.black).environment(\.locale, Locale(identifier: "en_GB")))
            renderer.scale = 1
            return renderer.cgImage!
        }
        let standard = render(.standard)
        let compact = render(.compact)
        let large = render(.large)
        let accessible = render(.large, scale: 1.4)
        precondition([compact, standard, large, accessible].map(\.height) == [52, 72, 100, 140])
        precondition(Set([compact, standard, large, accessible].map(\.width)).count == 1)
        print("PASS  rendered sizes change the actual guide row height, preserve the axis and honour text scale")
        let protected = render(.standard, title: String(localized: "Event details hidden"))
        let result = render(.standard, title: "North 4–0 South")
        precondition(CFEqual(protected.dataProvider!.data!, result.dataProvider!.data!))
        print("PASS  actual guide programme cells render the protected caption")
        let changed = render(.standard, title: "New listing")
        precondition(!CFEqual(changed.dataProvider!.data!, standard.dataProvider!.data!))
        print("PASS  a changed listing repaints the programme at the same time and station")
    }
}
