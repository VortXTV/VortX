// Offline renderer for the actual shared row, using the same signatures as the platform view checks.
import SwiftUI

@main @MainActor
enum LiveGuideRenderingTests {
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
        print("PASS  10,000 stations, 1,000 hidden. Inventory \(Int(built.timeIntervalSince(start) * 1000)) ms, filter and order \(Int(Date().timeIntervalSince(built) * 1000)) ms")
    }

    static func main() {
        channelManagement()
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
        let changed = render(.standard, title: "New listing")
        precondition(!CFEqual(changed.dataProvider!.data!, standard.dataProvider!.data!))
        print("PASS  a changed listing repaints the programme at the same time and station")
    }
}
