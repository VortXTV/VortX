// Live TV memory: per-profile favourites and recents, the previous channel, typed channel numbers and
// programme reminders. Android LiveTVPreferencesTest.kt and the web liveGuide.test.mjs check the same cases.
// Run: scripts/test-live-tv-preferences.sh

import Foundation

enum VortXEdgeAuth { static func sign(_ request: inout URLRequest) {} }

@MainActor private var failures = 0
@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() { print("PASS  \(name)") } else { failures += 1; print("FAIL  \(name)") }
}

@MainActor
private final class MemoryStorage: LiveTVStorage {
    var values: [String: Data] = [:]
    var refuseWrites = false
    var wrongType: String?
    var reads = 0
    var changed: (() -> Void)?
    func data(forKey key: String) -> Data? { reads += 1; return values[key] }
    func containsValue(forKey key: String) -> Bool { values[key] != nil || wrongType == key }
    func setData(_ data: Data?, forKey key: String) {
        if refuseWrites { return }
        if wrongType == key { wrongType = nil }
        values[key] = data
        changed?()
    }
}

@main
@MainActor
enum LiveTVPreferencesTests {
    static func main() async {
        library()
        numbers()
        stationNumbers()
        stationProtection()
        channelLayout()
        stationEdits()
        alternativeChannels()
        reminders()
        eventReminders()
        await fetchedReminders()
        scheduleAvailability()
        store()
        playback()
        if failures > 0 { print("\n\(failures) check(s) failed"); exit(1) }
        print("\nAll Live TV memory checks passed")
    }

    static func channel(_ id: String, _ name: String, type: String = "tv") -> LiveGuideChannel {
        LiveGuideChannel(id: id, type: type, name: name, logo: nil, addonBase: "https://a.example/manifest.json")
    }

    static func stationProtection() {
        let storage = MemoryStorage()
        let prefs = LiveTVPreferences(storage: storage, profileID: "Main")
        let owner = LiveGuideChannel.digest("synthetic-owner")
        let other = LiveGuideChannel.digest("other-owner")
        let source = LiveGuideChannel.digest("test-playlist")
        let group = "rail." + LiveGuideChannel.digest("test-group")
        let station = channel("test-channel", "Fixture station")
        var rules = LiveStationProtection()
        rules.settingsLocked = true
        rules.playlists[source] = .init(groups: [group: [station.lockKey]], channels: [])
        check("a removed source remains available only as an opaque editor choice",
              rules.editorSources(available: []) == [source] &&
              rules.editorSources(available: [other, source, other]) == [other, source])
        let prior = prefs.layoutRevision
        check("a stale editor cannot write a rule", !prefs.saveProtection(rules, replacing: .init(), owner: owner, current: { false }))
        check("the rule and settings lock are one device-only change",
              prefs.saveProtection(rules, replacing: .init(), owner: owner, current: { true }) &&
              prefs.layoutRevision != prior && prefs.protection(owner: owner) == rules)
        check("a stale snapshot cannot overwrite a lock", !prefs.saveProtection(.init(), replacing: .init(), owner: owner, current: { true }))
        prefs.bind(profileID: "Kids")
        check("the owner policy applies across profiles, never across accounts",
              prefs.protection(owner: owner) == rules && prefs.protection(owner: other) == .init())
        let slot = storage.values.keys.first { $0.hasPrefix("vortx.live.protection.") }!
        let encoded = String(decoding: storage.values[slot]!, as: UTF8.self)
        check("no source, user, PIN or channel labels are stored", !encoded.contains("test-") &&
              !encoded.contains("Fixture") && !encoded.contains("synthetic") && !encoded.contains("pin"))
        final class Grant { var current = true }
        let grant = Grant()
        storage.changed = { grant.current = false }
        let write = prefs.saveProtection(.init(), replacing: rules, owner: owner, current: { grant.current })
        check("an expiry during the write preserves the old lock bytes", !write &&
              storage.values[slot] == Data(encoded.utf8) && prefs.protection(owner: owner) == rules)
        var newer = rules
        newer.settingsLocked = false
        let newerBytes = try! JSONEncoder().encode(newer)
        grant.current = true
        storage.values[slot] = Data(encoded.utf8)
        storage.changed = { storage.values[slot] = newerBytes; grant.current = false }
        check("a conflicting writer retains its value during rollback", !prefs.saveProtection(.init(),
              replacing: rules, owner: owner, current: { grant.current }) && storage.values[slot] == newerBytes)
        storage.changed = nil
        storage.values[slot] = Data("{}".utf8)
        grant.current = true
        storage.changed = { grant.current = false }
        check("failed recovery cannot erase a damaged policy", !prefs.saveProtection(.init(), replacing: nil,
              owner: owner, current: { grant.current }) && storage.values[slot] == Data("{}".utf8))
        storage.changed = nil
        check("damaged filters close the guide and settings", prefs.protection(owner: owner) == nil)
        storage.values[slot] = nil
        storage.wrongType = slot
        check("unknown storage is not an empty rule", prefs.protection(owner: owner) == nil)
        var attempts = LivePINAttempts()
        var prompts = 0
        for _ in 0..<3 {
            check("incorrect PIN denies access", !attempts.verify(at: 100) { prompts += 1; return false })
        }
        check("cooldown survives new prompts and suppresses checks",
              !attempts.verify(at: 129) { prompts += 1; return true } && prompts == 3)
        check("a fresh PIN is required after cooldown", attempts.verify(at: 131) { true })
        let route = LivePINSession.Route.playlist(source)
        let viewer = UUID(), registry = UUID(), lifetime = UUID(), revision = UUID()
        var context = LivePINSession.Context(owner: owner, viewer: viewer, registry: registry,
                                              lifetime: lifetime, revision: revision, route: route)
        let session = LivePINSession(context: context, now: 200)
        check("an unverified session cannot present the protected editor", !session.permits(context, now: 201))
        check("a failed attempt does not unlock", !session.verify(context, now: 201) { false } && !session.permits(context, now: 201))
        check("an explicit approval admits only the original route",
              session.verify(context, now: 202) { true } && session.permits(context, now: 203))
        for alter in [
            { (c: inout LivePINSession.Context) in c.owner = other },
            { c in c.viewer = UUID() }, { c in c.registry = UUID() },
            { c in c.lifetime = UUID() }, { c in c.revision = UUID() },
            { c in c.route = .playlist(other) }, { c in c.route = .settings }
        ] {
            var stale = context
            alter(&stale)
            check("a changed authority cannot reuse a PIN approval", !session.permits(stale, now: 203))
        }
        check("expiry and monotonic clock rollback are denied", !session.permits(context, now: 322) &&
              !session.permits(context, now: 199))
        session.revoke()
        check("cancel, remount or background invalidates the old challenge",
              !session.permits(context, now: 203) && !session.verify(context, now: 203) { true })
        context.route = .settings
        let stale = LivePINSession(context: context, now: 1)
        check("a late PIN cannot approve an expired settings request", !stale.verify(context, now: 121) { true })
    }

    static func library() {
        let stations = LiveGuidePolicy.channels(from: [
            ("https://a.example/privateA/manifest.json", [("1", "tv", "One", nil)]),
            ("https://b.example/privateB/manifest.json", [("1", "tv", "Two", nil)])])
        check("each provider gets an opaque station identity",
              Set(stations.map(\.key)).count == 2 && stations.allSatisfy { $0.key.hasPrefix("station.") && $0.key.count == 72 })
        check("an ambiguous old favourite opens neither provider",
              LiveTVLibraryPolicy.channels(for: ["tv|1"], in: stations).isEmpty)
        check("a station follows its provider across reordering and cannot follow its replacement",
              LiveTVLibraryPolicy.channels(for: stations.map(\.key), in: stations.reversed()) == stations &&
              LiveTVLibraryPolicy.channels(for: [stations[1].key], in: [stations[0]]).isEmpty)
        let restored = LiveGuidePolicy.channels(from: [
            ("https://b.example/privateB/manifest.json", [("1", "tv", "Two", nil)])])
        let prefs = LiveTVPreferences(storage: MemoryStorage(), profileID: "A", now: Date(timeIntervalSince1970: 1_800_000_000))
        prefs.toggleFavourite("tv|1")
        prefs.toggleFavourite(stations[1].key)
        check("the old and new favourites resolve once when the other provider leaves",
              LiveTVLibraryPolicy.channels(for: prefs.favourites, in: restored) == restored)
        prefs.toggleFavourite(restored[0].key, legacy: restored[0].legacyKey)
        check("one removal clears both aliases for the restored station", prefs.favourites.isEmpty)
        check("numbers remain separate across providers", LiveChannelNumbers.numbers(for: stations)[stations[1].key] == 2)
        check("a bare station ID is ambiguous", LiveGuidePolicy.channelSteps(
            in: stations, type: "tv", id: "1", includingSingle: true) == nil)
        check("the selected provider can still restart its station", LiveGuidePolicy.channelSteps(
            in: stations, type: "tv", id: "1", stationKey: stations[1].stationKey, includingSingle: true)?.current == stations[1])

        var favourites = LiveTVLibraryPolicy.toggled("tv|1", in: [])
        favourites = LiveTVLibraryPolicy.toggled("tv|2", in: favourites)
        check("favourites keep the order they were added", favourites == ["tv|1", "tv|2"])
        check("toggling a favourite again removes it", LiveTVLibraryPolicy.toggled("tv|1", in: favourites) == ["tv|2"])
        let full = (0..<LiveTVLibraryPolicy.favouriteLimit).map { "tv|\($0)" }
        let overflow = LiveTVLibraryPolicy.toggled("tv|new", in: full)
        check("favourites stay bounded and keep the newest",
              overflow.count == LiveTVLibraryPolicy.favouriteLimit && overflow.last == "tv|new" && overflow.first == "tv|1")

        var recents: [String] = []
        for index in 1...12 { recents = LiveTVLibraryPolicy.opened("tv|\(index)", recents: recents) }
        check("recents keep the last ten, newest first", recents.count == 10 && recents.first == "tv|12" && recents.last == "tv|3")
        recents = LiveTVLibraryPolicy.opened("tv|5", recents: recents)
        check("opening a recent channel moves it to the front without a duplicate",
              recents.first == "tv|5" && recents.filter { $0 == "tv|5" }.count == 1 && recents.count == 10)
        check("the previous channel is the one opened before the latest", LiveTVLibraryPolicy.previous(in: recents) == "tv|12")
        check("there is no previous channel until two were opened",
              LiveTVLibraryPolicy.previous(in: ["tv|1"]) == nil && LiveTVLibraryPolicy.previous(in: []) == nil)
        var flip = ["tv|a", "tv|b"]
        flip = LiveTVLibraryPolicy.opened(LiveTVLibraryPolicy.previous(in: flip)!, recents: flip)
        check("previous channel flips between the last two", flip == ["tv|b", "tv|a"] && LiveTVLibraryPolicy.previous(in: flip) == "tv|a")

        let channels = [channel("1", "One"), channel("2", "Two"), channel("3", "Three")]
        check("saved keys resolve to channels in the saved order, skipping ones no longer listed",
              LiveTVLibraryPolicy.channels(for: ["tv|3", "tv|gone", "tv|1"], in: channels).map(\.name) == ["Three", "One"])
    }

    static func alternativeChannels() {
        let storage = MemoryStorage()
        let viewer = UUID()
        let live = LiveTVPreferences(storage: storage, profileID: viewer.uuidString)
        let provider = "https://source.invalid/secret-credential/manifest.json"
        let primary = LiveGuideChannel(id: "private-id", type: "tv", name: "Private name", logo: nil, addonBase: provider)
        let backup = channel("private-id", "Private name")
        let other = channel("other", "Private name")
        func scope(_ owner: String, _ base: String = "") -> LiveChannelLayout.Scope {
            .init(binding: live.binding, viewer: viewer, owner: owner, playlist: LiveGuideChannel.digest(base.isEmpty ? provider : base))
        }
        let slot = scope("owner-A")
        let ids = [backup.key, other.key]
        let existingRevision = live.layoutRevision
        let reads = storage.reads
        check("retired sessions cannot inspect alternative stations",
              live.alternatives(for: primary, scope: slot, current: { false }) == nil && storage.reads == reads)
        check("opening and cancelling an editor writes nothing",
              live.alternatives(for: primary, scope: slot, current: { true }) == .absent && storage.values.isEmpty)
        check("reject self, duplicates, malformed IDs and a misbound playlist",
              [[primary.key], [backup.key, backup.key], ["station." + String(repeating: "z", count: 64)], [provider]]
                .allSatisfy { !live.saveAlternatives($0, replacing: .absent, for: primary, scope: slot, current: { true }) } &&
              !live.saveAlternatives(ids, replacing: .absent, for: primary, scope: scope("owner-A", "different"), current: { true }) &&
              storage.values.isEmpty)
        check("losing ownership during the read prevents an alternative edit",
              !live.saveAlternatives(ids, replacing: .absent, for: primary, scope: slot,
                                      current: { storage.reads == reads + 1 }) && storage.values.isEmpty)
        check("only explicit station keys survive reopening, with no layout writes",
              live.saveAlternatives(ids, replacing: .absent, for: primary, scope: slot, current: { true }) &&
              live.layoutRevision == existingRevision && storage.values.count == 1 &&
              live.layout(for: slot, current: { true }) == LiveChannelLayout())
        let reopened = LiveTVPreferences(storage: storage, profileID: viewer.uuidString)
        let fresh = LiveChannelLayout.Scope(binding: reopened.binding, viewer: viewer, owner: "owner-A",
                                            playlist: LiveGuideChannel.digest(provider))
        check("alternative order persists locally with no alias, raw name, account or credential",
              reopened.alternatives(for: primary, scope: fresh, current: { true }) == .linked(ids) &&
              storage.values.allSatisfy { key, bytes in
                  let text = key + String(decoding: bytes, as: UTF8.self)
                  return LiveTVPreferences.profileKeyPrefixes.contains(where: key.hasPrefix) &&
                      !["private-id", "Private name", "https", "secret-credential", "owner-A"].contains(where: text.contains)
              })
        check("same-profile accounts, station and playlist boundaries never alias",
              live.alternatives(for: primary, scope: scope("owner-B"), current: { true }) == .absent &&
              live.alternatives(for: primary, scope: scope("owner-A", "other"), current: { true }) == nil &&
              live.alternatives(for: backup, scope: scope("owner-A", backup.addonBase), current: { true }) == .absent)
        check("a stale editor cannot overwrite a new choice",
              !live.saveAlternatives([], replacing: .absent, for: primary, scope: slot, current: { true }) &&
              live.alternatives(for: primary, scope: slot, current: { true }) == .linked(ids))
        guard let key = storage.values.keys.first else {
            check("a linked primary has a storage slot", false)
            return
        }
        for (label, bytes) in [
            ("invalid data", Data("unreadable".utf8)),
            ("oversized", Data(repeating: 0, count: 900_001)),
            ("empty list", Data("[]".utf8)),
            ("invalid station", Data(#"["invalid"]"#.utf8)),
            ("self", try! JSONEncoder().encode([primary.key])),
            ("duplicate", try! JSONEncoder().encode([backup.key, backup.key]))
        ] {
            storage.values[key] = bytes
            check("damaged links keep the provider restriction and require explicit repair (\(label))",
                  live.alternatives(for: primary, scope: slot, current: { true }) == .damaged &&
                  !live.saveAlternatives([], replacing: .absent, for: primary, scope: slot, current: { true }) &&
                  storage.values[key] == bytes &&
                  live.saveAlternatives(ids, replacing: .damaged, for: primary, scope: slot, current: { true }) &&
                  live.alternatives(for: primary, scope: slot, current: { true }) == .linked(ids))
        }
        storage.values[key] = nil
        storage.wrongType = key
        let beforeClear = live.alternativeRevision
        check("non-Data links remain distinct from an absent key until the editor explicitly clears them",
              live.alternatives(for: primary, scope: slot, current: { true }) == .damaged &&
              live.saveAlternatives([], replacing: .damaged, for: primary, scope: slot, current: { true }) &&
              live.alternativeRevision != beforeClear && storage.wrongType == nil &&
              live.alternatives(for: primary, scope: slot, current: { true }) == .absent)
        check("a stale repair cannot overwrite a relinked station",
              live.saveAlternatives(ids, replacing: .absent, for: primary, scope: slot, current: { true }) &&
              !live.saveAlternatives([], replacing: .damaged, for: primary, scope: slot, current: { true }))
        live.bind(profileID: UUID().uuidString)
        live.bind(profileID: viewer.uuidString)
        check("a profile round trip revokes open alternative actions",
              live.alternatives(for: primary, scope: slot, current: { true }) == nil &&
              !live.saveAlternatives([], replacing: .linked(ids), for: primary, scope: slot, current: { true }))
        check("unlinking the last channel removes only the alternative record",
              reopened.saveAlternatives([], replacing: .linked(ids), for: primary, scope: fresh, current: { true }) &&
              storage.values.isEmpty)
    }

    static func channelLayout() {
        let storage = MemoryStorage()
        let profile = UUID(), second = UUID()
        let live = LiveTVPreferences(storage: storage, profileID: profile.uuidString)
        let first = channel("private-channel", "Private channel name")
        let secondStation = channel("other", "Other")
        let group = "rail." + LiveGuideChannel.digest("Private group")
        let hidden = "rail." + LiveGuideChannel.digest("Not shown")
        let arriving = "rail." + LiveGuideChannel.digest("Later group")
        let source = LiveGuideChannel.digest("https://example.invalid/private-credential")
        let slot = LiveChannelLayout.Scope(binding: live.binding, viewer: profile, owner: "first", playlist: source)
        let other = LiveChannelLayout.Scope(binding: live.binding, viewer: profile, owner: "first",
                                            playlist: LiveGuideChannel.digest("https://example.invalid/second"))
        let sameProfile = LiveChannelLayout.Scope(binding: live.binding, viewer: profile, owner: "second", playlist: source)
        let empty = LiveChannelLayout()
        var layout = empty
        layout.toggleGroup(hidden)
        layout.toggleChannel(first.key)
        layout.groupOrder = .ascending
        layout.channelOrder = .descending
        layout.setHideNew(true, current: [group, hidden])
        check("hide new preserves both visible and deliberately hidden groups",
              !layout.hidesGroup(group) && layout.hidesGroup(hidden) && layout.hidesGroup(arriving))
        var later = layout
        later.setHideNew(false, current: [group, hidden, arriving])
        check("turning off hide new keeps groups already hidden and admits future groups",
              later.hidesGroup(arriving) && !later.hidesGroup("future"))
        layout.toggleGroup(arriving)
        check("a new group can be explicitly shown while the option stays on",
              !layout.hidesGroup(arriving) && layout.hideNew && layout.hidesChannel(first.key) && !layout.hidesChannel(secondStation.key))
        layout.moveFirst(group, groups: true)
        layout.moveFirst(first.key, groups: false)
        var off = layout
        off.setHideNew(false, current: [])
        check("disabling hide new restores only implicit hides",
              !off.hideNew && off.hidesGroup(hidden) && !off.hidesGroup("unknown"))
        let initialReads = storage.reads
        check("revoked sessions cannot even read a layout",
              live.layout(for: slot, current: { false }) == nil && storage.reads == initialReads)
        check("opening an untouched playlist writes nothing",
              live.layout(for: slot, current: { true }) == empty && storage.values.isEmpty)
        check("an edit requires current authority throughout the storage read",
              !live.save(layout, replacing: empty, for: slot, current: { storage.reads == initialReads + 1 }) && storage.values.isEmpty)
        check("a current viewer can customise one playlist",
              live.save(layout, replacing: empty, for: slot, current: { true }) &&
              live.layout(for: slot, current: { true }) == layout && storage.values.count == 1)
        check("no playlist credential, station name, raw ID, group name or account is stored",
              storage.values.allSatisfy { key, value in
                  let raw = key + String(decoding: value, as: UTF8.self)
                  return !["https", "example", "private-", "Private", "first", "Later group"].contains(where: raw.contains)
              })
        check("layouts do not follow another playlist, account with the same profile or stale editor",
              live.layout(for: other, current: { true }) == empty &&
              live.layout(for: sameProfile, current: { true }) == empty &&
              !live.save(off, replacing: empty, for: slot, current: { true }))
        var invalid = layout
        invalid.toggleChannel("https://invalid.example/credential")
        check("storage rejects names or credentials even if a malformed editor supplies them",
              !live.save(invalid, replacing: layout, for: slot, current: { true }))
        live.bind(profileID: second.uuidString)
        let secondSlot = LiveChannelLayout.Scope(binding: live.binding, viewer: second, owner: "first", playlist: source)
        check("profile switches revoke old layout reads and edits", live.layout(for: slot, current: { true }) == nil &&
              !live.save(empty, replacing: layout, for: slot, current: { true }) &&
              live.layout(for: secondSlot, current: { true }) == empty)
        live.bind(profileID: profile.uuidString)
        let fresh = LiveChannelLayout.Scope(binding: live.binding, viewer: profile, owner: "first", playlist: source)
        check("a return to the same profile needs a fresh editor and respects earlier choices",
              live.layout(for: slot, current: { true }) == nil && live.layout(for: fresh, current: { true }) == layout)
        let sibling = LiveChannelLayout.Scope(binding: live.binding, viewer: profile, owner: "first",
                                              playlist: LiveGuideChannel.digest("https://example.invalid/second"))
        live.toggleFavourite(first.key)
        check("reset removes only that playlist and leaves favourite channels alone",
              live.save(off, replacing: empty, for: sibling, current: { true }) &&
              live.save(empty, replacing: layout, for: fresh, current: { true }) &&
              live.layout(for: fresh, current: { true }) == empty && storage.values.count == 2 && live.isFavourite(first.key))
    }

    static func stationEdits() {
        let first = channel("first-private-id", "UK | Original name")
        let second = channel("second-private-id", "UK | News")
        let third = LiveGuideChannel(id: "third-private-id", type: "tv", name: "Sport", logo: nil,
                                     addonBase: "https://private.invalid", providerNumbers: [98])
        let rail = "rail." + LiveGuideChannel.digest("private group")
        var layout = LiveChannelLayout()
        let old = try! JSONDecoder().decode(LiveChannelLayout.self, from: Data(
            #"{"groupOrder":"playlist","channelOrder":"playlist","groupMoves":{},"channelMoves":{},"sequence":0,"hiddenGroups":[],"hiddenChannels":[]}"#.utf8))
        check("pre-editor layouts keep their original shape and settings", old == layout)
        check("names are bounded, trimmed and reject private addresses, controls and IDs",
              LiveChannelLayout.label("  Family  ") == "Family" &&
              ["", "   ", "raw\ntext", "https://a.invalid/a", "rtsp://secret", "x\u{202e}", "tv|first", first.key,
               String(repeating: "a", count: 81)].allSatisfy { LiveChannelLayout.label($0) == nil })
        layout.prefix = "uk |"
        check("strip only a leading literal, preserve entire labels and non-matches",
              layout.title(first.key, original: first.name) == "Original name" &&
              layout.title(second.key, original: "UK |") == "UK |" &&
              layout.title(first.key, original: "Not UK | HD") == "Not UK | HD")
        layout.setName("Home news", for: first.key)
        layout.setName("Top picks", for: rail)
        layout.setNumber(504, for: first.key)
        check("explicit names override an automatic prefix without changing provider labels",
              layout.title(first.key, original: first.name) == "Home news" &&
              layout.title(rail, original: "Original group") == "Top picks" && first.name == "UK | Original name")
        let start = layout
        layout.setHidden(true, keys: [first.key, second.key], groups: false)
        layout.setHidden(true, keys: [first.key], groups: false)
        check("batch hide is idempotent and undo restores the full prior edit",
              layout.hidesChannel(first.key) && layout.hidesChannel(second.key) && !start.hidesChannel(second.key))
        let limited = layout.withoutPersonalLabels
        check("revoking edit access keeps hidden channels but removes all personal labels and numbers",
              limited.hidesChannel(first.key) && limited.hidesChannel(second.key) && limited.prefix == nil &&
              limited.explicit.isEmpty && limited.alias(rail) == nil && limited.alias(first.key) == nil)
        layout = start
        let storage = MemoryStorage(), viewer = UUID()
        let prefs = LiveTVPreferences(storage: storage, profileID: viewer.uuidString)
        let inventory = [first, second, third]
        let reserve = prefs.numbering(for: inventory, binding: prefs.binding)
        let partial = LiveChannelNumbers.lineup([second], explicit: [first.key: 1])
        check("a missing manual station cannot silently assign its shortcut to another channel",
              partial.byNumber[1] == nil && partial.byKey[second.key] != 1)
        let moved = prefs.numbering(for: inventory, binding: prefs.binding, explicit: [first.key: 2, third.key: 504])
        check("manual numbers displace automatic positions, keep the removed provider code vacant, and allow partial input",
              moved.byNumber[2] == first && moved.byNumber[504] == third && moved.byNumber[98] == nil &&
              moved.prefixes.contains(50) && moved.byKey.count == 3 && moved.byNumber.count == 3)
        check("hidden numbers cannot preview or tune and resetting restores original reservations",
              moved.restricted(to: [first, second]).byNumber[504] == nil &&
              !moved.restricted(to: [first, second]).prefixes.contains(50) &&
              prefs.numbering(for: inventory, binding: prefs.binding).byKey == reserve.byKey)
        for invalid in [[first.key: 0], [first.key: 10000], [first.key: 98], [first.key: 1, second.key: 1]] {
            let checked = LiveChannelNumbers.lineup(inventory, explicit: invalid)
            check("conflicting or out-of-range numbers are not reassigned to any channel",
                  checked.conflict && invalid.values.allSatisfy { checked.byNumber[$0] == nil } &&
                  checked.byKey.count == 3 && checked.byNumber.count == 3)
        }
        let later = LiveChannelNumbers.lineup([second, third], explicit: [first.key: 98])
        check("a new provider cannot claim the manual number of an unavailable station",
              later.conflict && later.byNumber[98] == nil && later.byKey[third.key] != 98)
        let previousClaims = LiveChannelNumbers.lineup([second, third], previous: [second.key: 98], explicit: [first.key: 98])
        check("reserved and disputed manual numbers cannot return through earlier assignments",
              previousClaims.byNumber[98] == nil && previousClaims.byKey[second.key] != 98)
        let scope = LiveChannelLayout.Scope(binding: prefs.binding, viewer: viewer, owner: "owner-A",
                                            playlist: LiveGuideChannel.digest(first.addonBase))
        let original = LiveChannelLayout()
        check("explicit names and numbers survive a local save",
              prefs.save(layout, replacing: original, for: scope, current: { true }) &&
              prefs.layout(for: scope, current: { true }) == layout)
        storage.refuseWrites = true
        let priorRevision = prefs.layoutRevision
        check("failed playlist saves preserve the active editor and revision",
              !prefs.save(original, replacing: layout, for: scope, current: { true }) &&
              prefs.layoutRevision == priorRevision && prefs.layout(for: scope, current: { true }) == layout)
        storage.refuseWrites = false
        if let key = storage.values.keys.first(where: { $0.hasPrefix(LiveTVPreferences.layoutKey + ".") }) {
            let bytes = storage.values[key]
            for value in [Data("invalid".utf8), Data(repeating: 0, count: 900_001)] {
                storage.values[key] = value
                check("a damaged or oversized layout cannot fall back to revealing hidden stations",
                      prefs.layout(for: scope, current: { true }) == nil &&
                      !prefs.save(layout, replacing: original, for: scope, current: { true }))
            }
            storage.values[key] = nil
            storage.wrongType = key
            check("a non-data layout is also treated as unreadable", prefs.layout(for: scope, current: { true }) == nil)
            let revision = prefs.layoutRevision
            storage.refuseWrites = true
            check("repair requires authority and cannot claim a refused write",
                  prefs.needsRepair(scope, current: { true }) && !prefs.needsRepair(scope, current: { false }) &&
                  !prefs.repair(scope, current: { false }) && !prefs.repair(scope, current: { true }) &&
                  prefs.layoutRevision == revision)
            storage.refuseWrites = false
            check("explicit repair clears only the damaged layout and publishes its revision",
                  prefs.repair(scope, current: { true }) && prefs.layoutRevision != revision &&
                  prefs.layout(for: scope, current: { true }) == original && storage.wrongType == nil)
            storage.values[key] = bytes
            check("repair cannot erase a healthy layout after the dialog opened",
                  !prefs.repair(scope, current: { true }) && storage.values[key] == bytes)
        }
        var bad = layout
        bad.setName("https://a.invalid/token", for: first.key)
        check("an invalid layout never overwrites a good one", !prefs.save(bad, replacing: layout, for: scope, current: { true }))
        bad = layout
        bad.setNumber(504, for: second.key)
        check("even a malformed editor cannot save two identical numbers", !prefs.save(bad, replacing: layout, for: scope, current: { true }))
        layout.setName(nil, for: first.key)
        layout.setName(nil, for: rail)
        layout.setNumber(nil, for: first.key)
        layout.prefix = nil
        check("restoring the last override removes its storage", layout == original &&
              prefs.save(layout, replacing: start, for: scope, current: { true }))
        let collectionScope = LiveChannelLayout.Scope(binding: prefs.binding, viewer: viewer, owner: "owner-A",
                                                       playlist: LiveStationGroups.partition)
        var groups = LiveStationGroups()
        let chosen = LiveStationGroups.Group(name: "Household", members: [first.key, second.key])
        let following = LiveStationGroups.Group(name: "Weekend", following: rail)
        groups.items = [chosen, following]
        groups.home = chosen.id
        groups.favouriteOrder = [second.key, first.key]
        check("empty, duplicate and malformed groups are rejected", !LiveStationGroups.Group(name: "Empty").valid &&
              !LiveStationGroups.Group(name: "Both", following: rail, members: [first.key]).valid &&
              !LiveStationGroups.Group(name: "Bad", members: [first.key, first.key]).valid &&
              !LiveStationGroups.Group(name: "Bad", members: ["first-private-id"]).valid)
        var duplicate = groups
        duplicate.items.append(.init(name: "HOUSEHOLD", members: [third.key]))
        check("case-folded duplicate group names are rejected", !duplicate.valid)
        check("viewer-wide custom order, stable keys and home choice persist atomically",
              prefs.saveGroups(groups, replacing: .init(), scope: collectionScope, current: { true }) &&
              prefs.groups(for: collectionScope, current: { true }) == groups)
        check("no raw provider, name, IDs or address enter these preferences",
              storage.values.allSatisfy { key, data in
                  let text = key + String(decoding: data, as: UTF8.self)
                  return !["private-id", "private group", "Original name", "https", "owner-A"].contains(where: text.contains)
              })
        let other = LiveChannelLayout.Scope(binding: prefs.binding, viewer: viewer, owner: "owner-B",
                                            playlist: LiveStationGroups.partition)
        check("viewer-scoped records cannot be read after revocation or borrowed by another account",
              prefs.groups(for: collectionScope, current: { false }) == nil &&
              prefs.groups(for: other, current: { true }) == LiveStationGroups() &&
              !prefs.saveGroups(.init(), replacing: .init(), scope: collectionScope, current: { true }))
        storage.refuseWrites = true
        check("failed writes are reported and cannot update live presentation",
              !prefs.saveGroups(.init(), replacing: groups, scope: collectionScope, current: { true }) &&
              prefs.groups(for: collectionScope, current: { true }) == groups)
        storage.refuseWrites = false
        if let key = storage.values.keys.first(where: { $0.hasSuffix(".groups") }) {
            let bytes = storage.values[key]
            for value in [Data("invalid".utf8), Data(repeating: 0, count: 700_001)] {
                storage.values[key] = value
                check("damaged groups stay unavailable and cannot be overwritten with an empty draft",
                      prefs.groups(for: collectionScope, current: { true }) == nil &&
                      !prefs.saveGroups(groups, replacing: .init(), scope: collectionScope, current: { true }))
            }
            check("repair of unreadable groups leaves unrelated values intact",
                  prefs.repair(collectionScope, current: { true }) && storage.values[key] == nil &&
                  prefs.groups(for: collectionScope, current: { true }) == .init() &&
                  storage.values.keys.contains(where: { $0.hasPrefix(LiveTVPreferences.numbersKey + ".") }))
            storage.values[key] = bytes
            check("healthy groups cannot be cleared by a stale repair dialog",
                  !prefs.repair(collectionScope, current: { true }) && storage.values[key] == bytes)
        }
        prefs.bind(profileID: UUID().uuidString)
        check("a viewer switch revokes every pending group action",
              prefs.groups(for: collectionScope, current: { true }) == nil &&
              !prefs.saveGroups(.init(), replacing: groups, scope: collectionScope, current: { true }))
    }

    static func stationNumbers() {
        let storage = MemoryStorage()
        let live = LiveTVPreferences(storage: storage, profileID: "viewer")
        let first = channel("private-station", "Viewer Name")
        let second = channel("repeated", "Two")
        let numbered = LiveGuideChannel(id: "repeated", type: "tv", name: "Three", logo: nil,
                                        addonBase: "https://a.example/private-feed/manifest.json", providerNumbers: [701])
        let original = [first, second, numbered]
        let initial = live.numbering(for: original, binding: live.binding)
        check("first appearance keeps familiar positions and the sparse provider number",
              initial.byKey[first.key] == 1 && initial.byKey[second.key] == 2 && initial.byNumber[701] == numbered)
        var entry = LiveChannelNumberEntry()
        check("a sparse prefix waits for 701", entry.type(7, now: Date(), channelCount: 3, prefixes: initial.prefixes) == .waiting)
        check("number reservations never contain the name, channel ID or manifest",
              storage.values.values.allSatisfy { data in
                  let value = String(decoding: data, as: UTF8.self)
                  return !value.contains("private-") && !value.contains("Viewer Name") && !value.contains("example")
              })
        live.toggleFavourite(second.key)
        let partial = live.numbering(for: [first, channel("new", "New")], binding: live.binding)
        check("a missing favourite reserves its shortcut without a tune target", partial.byNumber[2] == nil)
        let again = LiveTVPreferences(storage: storage, profileID: "viewer")
        let restored = again.numbering(for: original.reversed(), binding: again.binding)
        check("reopening in another order restores the same numbers", restored.byKey == initial.byKey)
        let old = again.binding
        again.bind(profileID: "other")
        check("an old viewer cannot reserve numbers", again.numbering(for: original, binding: old).byKey.isEmpty)
        check("a different viewer starts with their own order",
              again.numbering(for: [second, first], binding: again.binding).byNumber[1] == second)
        let other = LiveGuideChannel(id: "repeated", type: "tv", name: "Other", logo: nil,
                                     addonBase: "https://other.example/manifest.json", providerNumbers: [701])
        let clash = again.numbering(for: [other, numbered, other], binding: again.binding)
        check("no duplicate number silently chooses a provider",
              clash.conflict && clash.byNumber[701] == nil && Set(clash.byKey.values).count == 2)
        let restricted = clash.restricted(to: [other])
        check("a hidden duplicate cannot silently reassign a disputed shortcut",
              restricted.byNumber[701] == nil && restricted.byKey[other.key] == clash.byKey[other.key] &&
              restricted.byKey[numbered.key] == nil && restricted.byNumber.count == 1)
        let one = initial.restricted(to: [first])
        check("a hidden station cannot be previewed and leaves no keypad prefix",
              one.byNumber[701] == nil && !one.prefixes.contains(70) && one.byNumber[1] == first)
        let large = (0..<5000).map { channel("station\($0)", "Station") }
        let all = again.numbering(for: large, binding: again.binding)
        check("5,000 stations use one lookup table in both directions",
              all.byKey.count == 5000 && large.allSatisfy { row in all.byKey[row.key].flatMap { all.byNumber[$0] } == row })
    }

    static func numbers() {
        let channels = (1...25).map { channel("\($0)", "Channel \($0)") }
        let numbers = LiveChannelNumbers.numbers(for: channels)
        check("channel numbers are list positions from one", numbers[channels[0].key] == 1 && numbers[channels[24].key] == 25)
        check("a number finds its channel and out of range finds none",
              LiveChannelNumbers.channel(number: 7, in: channels)?.name == "Channel 7"
                  && LiveChannelNumbers.channel(number: 0, in: channels) == nil
                  && LiveChannelNumbers.channel(number: 26, in: channels) == nil)

        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var entry = LiveChannelNumberEntry()
        check("a 2 waits because 20 to 25 could follow", entry.type(2, now: start, channelCount: 25) == .waiting && entry.digits == "2")
        check("a second digit that rules out a longer number is ready at once",
              entry.type(1, now: start.addingTimeInterval(0.4), channelCount: 25) == .ready(21))
        check("taking the number clears the buffer", entry.take() == 21 && entry.digits.isEmpty && !entry.isActive)

        check("a 3 is ready at once when no channel 30 or above exists",
              entry.type(3, now: start, channelCount: 25) == .ready(3))
        entry.clear()
        check("with exactly 20 channels a 2 waits, because 20 is still a channel",
              entry.type(2, now: start, channelCount: 20) == .waiting && entry.digits == "2")
        check("and the 0 that makes 20 is ready at once", entry.type(0, now: start, channelCount: 20) == .ready(20))
        entry.clear()
        check("with exactly 20 channels a 3 is ready at once", entry.type(3, now: start, channelCount: 20) == .ready(3))
        entry.clear()
        _ = entry.type(1, now: start, channelCount: 250)
        check("the buffer is due once the pause passes", !entry.isDue(now: start.addingTimeInterval(1.0))
                  && entry.isDue(now: start.addingTimeInterval(LiveChannelNumberEntry.timeout)))
        _ = entry.type(4, now: start.addingTimeInterval(1), channelCount: 250)
        check("each digit restarts the pause", !entry.isDue(now: start.addingTimeInterval(1 + LiveChannelNumberEntry.timeout - 0.1)))
        entry.deleteLast()
        check("delete removes the last digit", entry.digits == "1" && entry.number == 1)
        entry.deleteLast()
        check("deleting the only digit empties the buffer", !entry.isActive && entry.number == nil && entry.take() == nil)

        _ = entry.type(0, now: start, channelCount: 25)
        check("a leading zero waits for the real number", entry.digits == "0")
        check("and the next digit reads past it", entry.type(5, now: start, channelCount: 25) == .ready(5))
        entry.clear()
        var long = LiveChannelNumberEntry()
        var steps: [LiveChannelNumberEntry.Step] = []
        for digit in [1, 0, 0, 0] { steps.append(long.type(digit, now: start, channelCount: 99_999)) }
        check("four digits are always ready", steps.last == .ready(1000) && long.digits == "1000")
        check("a fifth digit typed before the number is taken starts over rather than growing past four",
              long.type(1, now: start, channelCount: 99_999) == .waiting && long.digits == "1" && long.number == 1)
    }

    static func reminders() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func reminder(_ key: String, start minutes: Double, length: Double = 60, title: String = "Show") -> LiveReminder {
            LiveReminder(channelKey: key, channelName: "One", title: title,
                         start: now.addingTimeInterval(minutes * 60), end: now.addingTimeInterval((minutes + length) * 60))
        }
        let soon = reminder("tv|1", start: 30, title: "Soon")
        let later = reminder("tv|2", start: 90, title: "Later")
        var list = LiveReminderPolicy.toggled(later, in: [], now: now)
        list = LiveReminderPolicy.toggled(soon, in: list, now: now)
        check("reminders sort by start time", list.map(\.title) == ["Soon", "Later"])
        check("toggling the same programme again cancels it",
              LiveReminderPolicy.toggled(reminder("tv|1", start: 30, title: "Renamed"), in: list, now: now).map(\.title) == ["Later"])
        check("a reminder is one channel at one start time",
              soon.id == "tv|1@1800001800" && soon.id != reminder("tv|1", start: 31).id)

        let programme = LiveGuideProgramme(id: "p", title: "P", start: now.addingTimeInterval(60), end: now.addingTimeInterval(3600), overview: nil)
        check("only programmes that have not started can be reminded",
              LiveReminderPolicy.canRemind(programme, now: now) && !LiveReminderPolicy.canRemind(programme, now: now.addingTimeInterval(60)))

        let lead = LiveReminderPolicy.leadTime
        check("a reminder is not due before its lead time", LiveReminderPolicy.due(list, now: now.addingTimeInterval(30 * 60 - lead - 1)).isEmpty)
        check("it is due from the lead time until the programme ends",
              LiveReminderPolicy.due(list, now: now.addingTimeInterval(30 * 60 - lead)).map(\.title) == ["Soon"]
                  && LiveReminderPolicy.due(list, now: now.addingTimeInterval(87 * 60)).map(\.title) == ["Soon"]
                  && LiveReminderPolicy.due(list, now: now.addingTimeInterval(90 * 60)).map(\.title) == ["Later"])
        check("two due at once show soonest first",
              LiveReminderPolicy.due(list, now: now.addingTimeInterval(90 * 60 - lead)).map(\.title) == ["Soon", "Later"])
        check("the next wake is the soonest lead time still ahead",
              LiveReminderPolicy.nextWake(list, now: now) == now.addingTimeInterval(30 * 60 - lead)
                  && LiveReminderPolicy.nextWake(list, now: now.addingTimeInterval(30 * 60)) == now.addingTimeInterval(90 * 60 - lead))
        check("finished programmes are dropped", LiveReminderPolicy.pruned(list, now: now.addingTimeInterval(91 * 60)).map(\.title) == ["Later"])

        var many: [LiveReminder] = []
        for index in 0..<(LiveReminderPolicy.limit + 5) {
            many = LiveReminderPolicy.toggled(reminder("tv|\(index)", start: Double(10 + index)), in: many, now: now)
        }
        check("reminders stay bounded, keeping the soonest",
              many.count == LiveReminderPolicy.limit && many.first?.channelKey == "tv|0")

        let encoded = LiveReminderPolicy.encode([soon])
        let json = encoded.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        check("reminders store start and end as whole seconds", json.contains("\"start\":1800001800") && json.contains("\"end\":1800005400"))
        check("stored reminders read back", LiveReminderPolicy.decode(encoded) == [soon])
        check("unreadable reminder data reads as none", LiveReminderPolicy.decode(Data("nope".utf8)).isEmpty && LiveReminderPolicy.decode(nil).isEmpty)
    }

    static func scheduleAvailability() {
        let storage = MemoryStorage(), now = Date(timeIntervalSince1970: 1_800_000_000)
        let prefs = LiveTVPreferences(storage: storage, profileID: "viewer", now: now)
        let registry = UUID(), binding = prefs.binding
        let a = channel("1", "One"), b = channel("2", "Two")
        let reminder = LiveReminder(channelKey: a.key, channelName: a.name, title: "Match", start: now, end: now.addingTimeInterval(300))
        prefs.toggleReminder(reminder, now: now)
        let saved = storage.values
        prefs.declineSchedule(a, binding: UUID(), registry: registry)
        check("an obsolete guide cannot change the active viewer's reminder eligibility",
              prefs.declinedSchedules(registry: registry).isEmpty)
        prefs.declineSchedule(a, binding: binding, registry: registry)
        let declined = prefs.declinedSchedules(registry: registry)
        check("guide opt-out hides ongoing reminder actions without erasing user memory",
              declined == [a.key] && storage.values == saved && prefs.reminders == [reminder] &&
              !LiveReminderPolicy.allowed(key: a.key, disabled: declined, stations: [a, b]) &&
              !LiveReminderPolicy.allowed(key: a.legacyKey!, disabled: declined, stations: [a, b]) &&
              LiveReminderPolicy.allowed(key: b.key, disabled: declined, stations: [a, b]))
        let duplicates = LiveGuidePolicy.channels(from: [
            (a.addonBase, [(a.id, a.type, a.name, nil)]),
            ("https://other.invalid/manifest.json", [(a.id, a.type, "Other", nil)])
        ])
        check("an ambiguous legacy reminder stays dormant while either potential provider has opted out",
              !LiveReminderPolicy.allowed(key: a.legacyKey!, disabled: declined, stations: duplicates) &&
              LiveReminderPolicy.allowed(key: duplicates[1].key, disabled: declined, stations: duplicates))
        check("another registry cannot inherit a hard schedule refusal", prefs.declinedSchedules(registry: UUID()).isEmpty)
        prefs.bind(profileID: "another", now: now)
        check("another viewer cannot inherit schedule refusals", prefs.declinedSchedules(registry: registry).isEmpty)
    }

    static func fetchedReminders() async {
        let station = channel("news", "News")
        let other = LiveGuideChannel(id: station.id, type: station.type, name: station.name, logo: nil,
                                     addonBase: "https://other.invalid/manifest.json")
        let now = ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")!
        for (identity, redirect, trusted) in [
            (#""id":"news","type":"tv","#, false, true),
            (#""id":"news","type":"tv","#, true, false),
            (#""id":"news","#, false, false), (#""type":"tv","#, false, false), ("", false, false)
        ] {
            var publications = 0, clock = now
            let model = LiveGuideModel(current: { true }, clock: { clock }, onLoaded: { _, _, _ in publications += 1 }) { request in
                let body = """
                    {"meta":{\(identity)"videos":[
                        {"id":"current","title":"Morning","released":"2027-01-15T08:00:00Z"},
                        {"id":"next","title":"Bulletin","released":"2027-01-15T08:10:00Z"},
                        {"title":"Weather","released":"2027-01-15T08:20:00Z"}]}}
                    """
                let url = redirect ? LiveGuidePolicy.metaURL(for: other)! : request.url!
                return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            model.request(station)
            for _ in 0..<20 { await Task.yield() }
            guard case let .loaded(rows) = model.schedules[station], rows.count == 3 else {
                check("guide preserves display rows including a missing event ID", false)
                continue
            }
            check("only the requested station publishes a schedule or identifies a restart",
                  publications == (trusted ? 1 : 0) && model.admitsReminder(rows[1], for: station) == trusted &&
                  (LiveGuidePolicy.restartProgramme(in: rows, channelID: station.id, at: now) != nil) == trusted)
            for row in rows.dropFirst() {
                let saved = LiveReminder(channelKey: station.key, channelName: station.name, title: row.title,
                                         start: row.start, end: row.end)
                let candidate = LiveReminderPolicy.reminder(for: station, programme: row, in: [])
                check("only exact station evidence admits creating and cancelling a reminder",
                      LiveReminderPolicy.canRemind(row, now: now) == trusted && (candidate != nil) == trusted &&
                      (LiveReminderPolicy.reminder(for: station, programme: row, in: [saved]) != nil) == trusted &&
                      LiveReminderPolicy.reminder(for: other, programme: row, in: []) == nil)
                if trusted {
                    check("no provider ID means an explicit slot only", (candidate?.event == nil) == row.id.isEmpty)
                }
            }
            clock = now.addingTimeInterval(15 * 60)
            check("an open menu loses access at refresh time", !model.admitsReminder(rows[2], for: station))
        }
    }

    static func eventReminders() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let station = channel("news", "News")
        let other = LiveGuideChannel(id: station.id, type: station.type, name: station.name, logo: nil,
                                     addonBase: "https://other.invalid/manifest.json")
        let rawID = "provider-private-event"
        func listing(_ minute: Int, _ id: String = "provider-private-event", _ title: String = "News") -> LiveGuidePolicy.VideoInput {
            let raw = minute < 0 ? "undated" : ISO8601DateFormatter().string(from: now.addingTimeInterval(Double(minute) * 60))
            return .init(id: id, title: title, name: nil, released: raw, overview: nil)
        }
        func guide(_ rows: [LiveGuidePolicy.VideoInput], _ source: LiveGuideChannel? = nil) -> [LiveGuideProgramme] {
            LiveGuidePolicy.programmes(from: rows, station: source ?? station)
        }
        func at(_ raw: String, _ id: String = "event") -> LiveGuidePolicy.VideoInput {
            .init(id: id, title: "News", name: nil, released: raw, overview: nil)
        }
        check("a real leap day with an explicit offset supports an event",
              guide([at("2028-02-29T00:00:00.000+05:30")]).first?.occurrence != nil)
        for date in ["2027-02-29T12:00:00Z", "2028-02-30T07:00:00+01:00", "2027-04-31T10:00:00Z"] {
            check("an impossible calendar day cannot move a reminder", guide([at(date)]).allSatisfy { $0.occurrence == nil })
        }
        let boundary = guide([at("2027-02-28T12:00:00Z"), at("2027-02-29T00:00:00Z", "next")])
        check("a normalized invalid next start cannot change a reminder's end",
              boundary.count == 1 || boundary.first?.occurrence == nil)
        let original = guide([listing(10)])[0]
        let first = LiveReminderPolicy.reminder(for: station, programme: original, in: [])!
        let repeated = guide([listing(10), listing(20)])[0]
        check("a verified repeated ID stays a manual slot on its own station",
              LiveReminderPolicy.reminder(for: station, programme: repeated, in: [])?.slot == first.slot &&
              LiveReminderPolicy.reminder(for: other, programme: repeated, in: []) == nil)
        if case let .loaded(rows) = LiveGuideModel.Schedule.loaded([original]).unexpired(at: now) {
            check("retained listings cannot cancel a saved reminder after refresh fails",
                  LiveReminderPolicy.reminder(for: station, programme: rows[0], in: [first]) == nil)
        } else { check("retained listings stay visible", false) }
        check("a warm store cannot revive yesterday's reminder when the provider recycles its ID",
              LiveReminderPolicy.reconciled([first], channel: station, programmes: guide([listing(1450)]), now: first.end).isEmpty)
        check("only the attributed station supplies an opaque event", first.event?.count == 64 &&
              LiveGuidePolicy.programmes(from: [listing(10)])[0].occurrence == nil &&
              LiveReminderPolicy.reminder(for: other, programme: original, in: []) == nil)
        for rows in [[listing(10), listing(-1)], [listing(10), listing(40)],
                     [listing(10), listing(10, "second")], [listing(10, station.id)],
                     [listing(10, " null ")], [listing(10, "NULL")], [listing(10, "")]] {
            check("a repeated identifier, tied time or placeholder cannot authorize a move",
                  guide(rows).allSatisfy { $0.occurrence == nil })
        }
        let storage = MemoryStorage()
        let live = LiveTVPreferences(storage: storage, profileID: "A", now: now)
        let binding = live.binding
        live.toggleReminder(first, now: now)
        var stable = true
        for step in 20..<120 {
            let rows = guide([listing(10, "different"), listing(step)])
            live.reconcile(station, programmes: rows, binding: binding, now: now)
            stable = stable && live.reminders.count == 1 && live.reminders.first?.id == first.id &&
                live.reminders.first?.start == rows[1].start && live.reminders.first?.end == rows[1].end
        }
        let moved = live.reminders[0]
        check("one reminder follows a hundred edits without scheduling a second banner",
              stable && live.dueReminders(now: original.start).isEmpty && live.dueReminders(now: moved.start) == [moved])
        let bytes = storage.values["vortx.live.reminders.A"]!
        let raw = String(decoding: bytes, as: UTF8.self)
        check("persistent reminders contain no transport URL or raw event id",
              !raw.contains(rawID) && !raw.contains("a.example") && LiveReminderPolicy.decode(bytes) == [moved])
        let legacy = LiveReminder(channelKey: station.legacyKey!, channelName: "One", title: "Old",
                                  start: original.start, end: original.end)
        let collided = [legacy, moved]
        check("a legacy time-only reminder is never upgraded or displaced",
              LiveReminderPolicy.reconciled(collided, channel: station, programmes: [original], now: now) == collided &&
              LiveReminderPolicy.reminder(for: station, programme: original, in: [legacy])?.event == nil)
        let timeOnly = LiveReminder(channelKey: station.key, channelName: "One", title: "Old",
                                    start: moved.start, end: moved.end)
        check("a manual cancellation survives gaining or losing an ID",
              LiveReminderPolicy.toggled(timeOnly, in: [moved], now: now).isEmpty &&
              LiveReminderPolicy.toggled(moved, in: [timeOnly], now: now).isEmpty)
        let foreign = guide([listing(40)], other)
        let wrong = guide([listing(119, "unrelated")])[0]
        check("a different event cannot cancel a reminder in the same slot",
              LiveReminderPolicy.reminder(for: station, programme: wrong, in: [moved]) == nil)
        for rows in [guide([listing(45, rawID, "New title")]), guide([listing(35), listing(60)]),
                     guide([listing(30), listing(-1)]), foreign, []] {
            live.reconcile(station, programmes: rows, binding: binding, now: now)
        }
        let stale: String? = live.watchReminder(first) { _ in "old banner" }
        live.dismissReminder(first)
        check("reused IDs, stale banners and other stations leave the saved airing intact",
              stale == nil && live.reminders == [moved])
        let duplicate = [first, moved]
        check("duplicate saved occurrences remain untouched",
              LiveReminderPolicy.reconciled(duplicate, channel: station, programmes: guide([listing(70)]), now: now) == duplicate)
        live.bind(profileID: "B", now: now)
        live.bind(profileID: "A", now: now)
        live.reconcile(station, programmes: guide([listing(40)]), binding: binding, now: now)
        check("a retired guide cannot change a returning profile's reminders", live.reminders == [moved])
        live.dismissReminder(moved)
        live.reconcile(station, programmes: guide([listing(45)]), binding: live.binding, now: now)
        check("a later schedule cannot recreate a dismissed reminder", live.reminders.isEmpty)
    }

    static func playback() {
        let storage = MemoryStorage()
        let prefs = LiveTVPreferences(storage: storage, profileID: "A")
        let a = channel("a", "News")
        let b = channel("b", "Sport")
        func confirm(_ visit: LiveTVPreferences.Visit, _ channel: LiveGuideChannel) {
            prefs.confirmPlayback(visit, type: channel.type, libraryID: channel.id, videoID: channel.id)
        }
        let cancelled = prefs.beginPlayback(a)
        check("choosing a source does not record a visit", prefs.recents.isEmpty && storage.values.isEmpty)
        let current = prefs.beginPlayback(b)
        confirm(cancelled, a)
        confirm(current, a)
        prefs.confirmPlayback(current, type: b.type, libraryID: b.id, videoID: "recording")
        prefs.confirmPlayback(current, type: "movie", libraryID: b.id, videoID: b.id)
        check("superseded, mismatched and on-demand callbacks are inert", prefs.recents.isEmpty)
        confirm(current, b)
        check("a confirmed station is restored from its opaque key",
              LiveTVPreferences(storage: storage, profileID: "A").recents == [b.stationKey])
        prefs.recordOpened("tv|a")
        confirm(prefs.beginPlayback(a), a)
        confirm(current, b)
        check("a legacy alias migrates and late frames leave previous stable",
              prefs.recents == [a.stationKey, b.stationKey] && prefs.previousKey == b.stationKey)
        confirm(prefs.beginPlayback(b), b)
        confirm(prefs.beginPlayback(b), b)
        let other = channel("a", "Cup", type: "sport")
        confirm(prefs.beginPlayback(other), other)
        check("repeat playback deduplicates and events stay out", prefs.recents == [b.stationKey, a.stationKey])
        let old = prefs.beginPlayback(a)
        prefs.bind(profileID: "B")
        confirm(old, a)
        check("a frame from another viewer cannot write", prefs.recents.isEmpty)
        prefs.bind(profileID: "A")
        confirm(old, a)
        let erased = prefs.beginPlayback(a)
        prefs.reload()
        confirm(erased, a)
        check("profile round trips and reload retire pending visits", prefs.previousKey == a.stationKey)
    }

    static func store() {
        let storage = MemoryStorage()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let prefs = LiveTVPreferences(storage: storage, profileID: "A", now: now)
        let original = prefs.binding
        prefs.bind(profileID: "B")
        prefs.bind(profileID: "A")
        check("a previous profile menu cannot regain authority", prefs.binding != original)
        let owner = prefs.binding
        prefs.reload(now: now)
        check("an account memory purge also retires menus", prefs.binding != owner)
        prefs.toggleFavourite("tv|1")
        prefs.recordOpened("tv|1")
        prefs.recordOpened("tv|2")
        check("the store answers favourites and the previous channel", prefs.isFavourite("tv|1") && prefs.previousKey == "tv|1")
        check("each list is saved under its own key for the profile",
              storage.values.keys.sorted() == ["vortx.live.favorites.A", "vortx.live.recents.A"])
        check("lists are saved as JSON string arrays",
              storage.values["vortx.live.recents.A"].flatMap { String(data: $0, encoding: .utf8) } == "[\"tv|2\",\"tv|1\"]")

        prefs.bind(profileID: "B", now: now)
        check("another profile starts empty", prefs.favourites.isEmpty && prefs.recents.isEmpty && prefs.previousKey == nil)
        prefs.recordOpened("tv|9")
        prefs.bind(profileID: "A", now: now)
        check("switching back restores the first profile's channels", prefs.recents == ["tv|2", "tv|1"] && prefs.isFavourite("tv|1"))

        let reminder = LiveReminder(channelKey: "tv|1", channelName: "One", title: "News",
                                    start: now.addingTimeInterval(600), end: now.addingTimeInterval(4200))
        prefs.toggleReminder(reminder, now: now)
        check("a reminder is kept for the profile", prefs.hasReminder(channelKey: "tv|1", start: reminder.start)
                  && storage.values["vortx.live.reminders.A"] != nil)
        check("it is due near its start", prefs.dueReminders(now: now.addingTimeInterval(600 - LiveReminderPolicy.leadTime)) == [reminder])
        prefs.dismissReminder(reminder)
        check("dismissing a reminder removes it", prefs.reminders.isEmpty && !prefs.hasReminder(channelKey: "tv|1", start: reminder.start))
        check("dismissing the last reminder removes its saved key", storage.values["vortx.live.reminders.A"] == nil)
        prefs.toggleFavourite("tv|1")
        check("taking out the last favourite removes its saved key",
              prefs.favourites.isEmpty && storage.values["vortx.live.favorites.A"] == nil)

        // Watch on a reminder banner: the channel is found first, and only a channel that opens uses the reminder up.
        prefs.toggleReminder(reminder, now: now)
        let unlisted: String? = prefs.watchReminder(reminder) { _ in nil }
        check("Watch on a channel that is not listed right now opens nothing and keeps the reminder",
              unlisted == nil && prefs.hasReminder(channelKey: "tv|1", start: reminder.start))
        let opened = prefs.watchReminder(reminder) { key in key == "tv|1" ? "One" : nil }
        check("Watch on a listed channel opens it and the reminder is done",
              opened == "One" && !prefs.hasReminder(channelKey: "tv|1", start: reminder.start)
                  && storage.values["vortx.live.reminders.A"] == nil)

        storage.values["vortx.live.reminders.A"] = LiveReminderPolicy.encode([reminder])
        let reopened = LiveTVPreferences(storage: storage, profileID: "A", now: now.addingTimeInterval(5000))
        check("a reminder for a finished programme is dropped on load", reopened.reminders.isEmpty)
        storage.values["vortx.live.favorites.A"] = Data("{broken".utf8)
        check("unreadable saved lists read as empty", LiveTVPreferences(storage: storage, profileID: "A", now: now).favourites.isEmpty)
    }
}
