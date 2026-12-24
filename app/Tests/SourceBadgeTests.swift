import Foundation

@main
enum SourceBadgeTests {
    typealias Item = [String: Any]
    static func main() throws {
        func read(_ file: String) throws -> Item {
            let data = try Data(contentsOf: URL(fileURLWithPath: "test/fixtures/\(file)-v1.json"))
            return try JSONSerialization.jsonObject(with: data) as! Item
        }
        let fixture = try read("source-badges")
        var checked = 0
        var failed = 0
        func check(_ ok: Bool, _ name: String) {
            checked += 1
            if !ok { failed += 1; print("FAIL \(name)") }
        }
        let prior = SourceBadgeChoice(style: "tinted", seen: true, tints: ##"{"audio":"#123456"}"##)
        let unchanged = SourceBadgePatch(settings: ["accent": "ember"])
        check(unchanged.isEmpty && unchanged.applied(to: prior) == prior, "omitted settings preserve prior values")
        for invalid: Any in [NSNull(), "{}", [1], ["unknown": "#123456"], ["size": "#12345678"]] {
            let patch = SourceBadgePatch(settings: ["badgeTints": invalid, "badgeStyle": "bogus", "badgeStyleChooserSeen": 1])
            check(patch.isEmpty && patch.applied(to: prior) == prior, "invalid field cannot clear a valid preference")
        }
        let cleared = SourceBadgePatch(settings: ["badgeTints": Item()]).applied(to: prior)
        check(cleared.seen && cleared.style == prior.style && cleared.tints.isEmpty, "empty object clears only tints")
        let clear = SourceBadgePatch(from: prior, to: cleared)
        check(clear.style == nil && clear.seen == nil && clear.tints == [:], "sparse tint reset")
        for index in 0..<100 {
            let hex = String(format: "#%06x", 0xaabb00 + index)
            let edit = SourceBadgePatch(settings: ["badgeStyleChooserSeen": true, "badgeStyle": "tinted",
                "badgeTints": ["size": hex, "audio": "#ff0033", "unexpected": "#FFFFFF", "quality": "bad"]])
            let one = unchanged.applied(to: edit.applied(to: .init()))
            let two = edit.applied(to: unchanged.applied(to: .init()))
            check(one == two && one.seen && one.style == "tinted" &&
                one.json == "{\"audio\":\"#FF0033\",\"size\":\"\(hex.uppercased())\"}", "profile wire round trip")
            check(SourceBadgePatch(from: one, to: one).isEmpty, "identical choice never writes")
        }
        let accepted = #"{"kind":"profile_features","badgeSettingsVersion":1}"#
        check(NativeBadgeRecord.accepts(accepted), "exact profile feature")
        for bad in ["", "{}", accepted.replacingOccurrences(of: ":1", with: ":true"),
                    accepted.replacingOccurrences(of: ":1", with: ":1.0"),
                    accepted.replacingOccurrences(of: ":1", with: ":2"),
                    accepted.replacingOccurrences(of: ":1", with: #":1,"extra":1"#),
                    accepted.replacingOccurrences(of: ":1", with: #":1,"badgeSettingsVersion":1"#)] {
            check(!NativeBadgeRecord.accepts(bad), "refuse unknown feature")
        }
        let id = UUID().uuidString
        func snapshot(_ rev: VortxJSON = .integer(0), child: Bool = false, deleted: Bool = false) -> VortxJSON {
            .object(["activeProfileId": .string(id), "roster": .object(["profiles": .object([id: .object([
                "id": .string(id), "rev": rev, "deleted": .bool(deleted), "parental": .object(["kids": .bool(child)]),
                "settings": .object(["badgeStyle": .string("plain"),
                    "badgeTints": .object(["audio": .string("#ffeedd"), "Audio": .string("#000000")])])
            ])])])])
        }
        let admitted = NativeBadgeRecord(state: snapshot(), id: id)!
        check(admitted.values.style == "plain" && admitted.values.seen == nil &&
            admitted.values.tints == ["audio": "#FFEEDD"], "case-sensitive category and replacement colour")
        check(NativeBadgeRecord(state: snapshot(.integer(1)), id: id) != admitted, "stale profile receipt")
        check(NativeBadgeRecord(state: snapshot(.integer(-1)), id: id) == nil, "invalid revision")
        check(NativeBadgeRecord(state: snapshot(.number(1)), id: id) == nil, "float revision")
        check(NativeBadgeRecord(state: snapshot(child: true), id: id) == nil, "child profile")
        check(NativeBadgeRecord(state: snapshot(deleted: true), id: id) == nil, "deleted profile")
        check(NativeBadgeRecord(state: snapshot(), id: UUID().uuidString) == nil, "different profile")
        check(admitted.action(clear) == .object(["type": .string("patch_profile"), "id": .string(id),
            "edits": .array([.object(["field": .string("badgeTints"), "value": .object([:])])])]), "typed reset")
        check(admitted.action(unchanged) == nil, "no implicit profile edit")
        check(admitted.values.difference(from: admitted.values).isEmpty, "unchanged remote never replaces restore")
        check(admitted.values.difference(from: clear).applied(to: prior).tints == ["audio": "#FFEEDD"],
              "new remote replaces old tint")
        let grammar = fixture["pathGrammar"] as! Item
        for vector in grammar["parseVectors"] as! [Item] {
            let d = vector["d"] as! String
            let got = SourceBadgePath.parse(d)
            if let want = vector["segments"] as? [[Any]] {
                check(got?.count == want.count && zip(got ?? [], want).allSatisfy { pair in
                    pair.0.command == pair.1.first as? String && pair.0.values == pair.1.dropFirst().map { $0 as! Double }
                }, d)
            } else { check(got == nil, d) }
        }
        for (name, shape) in SourceBadgeBook.shared.shapes {
            for path in shape.paths { check(!path.segments.isEmpty, name) }
        }
        for vector in fixture["resolveVectors"] as! [Item] {
            let value = vector["from"] as! String
            let got = SourceBadge.resolve(vector["kind"] as! String, value)
            check(got?.spec.id == vector["badge"] as? String && got?.spec.category == vector["category"] as? String &&
                  got?.label == vector["label"] as? String && got?.shortLabel == vector["shortLabel"] as? String &&
                  got?.spoken == vector["spoken"] as? String, "\(value): \(got?.spoken ?? "unclassified")")
        }
        let rows = fixture["rows"] as! Item
        let extra = rows["extraCases"] as! [Item]
        let all = (try read("source-row-facts")["cases"] as! [Item]) + extra
        for vector in (rows["vectors"] as! [Item]) + extra {
            let name = (vector["case"] ?? vector["id"]) as! String
            let sample = all.first { $0["id"] as? String == name }!
            let expected = sample["expect"] as! Item
            let stream = sample["stream"] as! Item
            let torrent = stream["infoHash"] is String && !(stream["url"] is String) && !(stream["nzbUrl"] is String)
            for device in ["appleTv", "appleTvCompact", "iPhone", "iPhoneCompactLabels", "mac"] {
                guard let want = (vector["devices"] as! Item)[device] as? Item else { continue }
                let row = SourceBadgeRow(quality: expected["qualityPill"] as? String,
                                         addon: sample["addon"] as! String, torrent: torrent,
                                         cached: expected["showsCached"] as! Bool, pills: expected["trailingPills"] as! [String],
                                         facts: expected["facts"] as! [String], device: device,
                                         languageCodes: expected["languageCodes"] as? [String] ?? [])
                for (line, parts) in [("badges", row.head), ("facts", row.tail)] {
                    let ids = (want[line] as! [Item]).map { ($0["badge"] ?? $0["capsule"] ?? $0["keep"]) as! String }
                    check(parts.map(\.id) == ids, "\(name) \(device) \(line)")
                }
            }
        }
        let remembered = SourceBadgeRow(quality: "4K", addon: "Example", torrent: true, cached: true, pills: ["DV"],
                                        facts: [], device: "appleTv", release: "Played fine")
        check(remembered.head.map(\.id) == ["quality.4k", "addon", "torrent", "cached.cached", "release", "range.dv"],
              "release order")
        let labels = SourceBadgeRow(quality: nil, addon: "Example", torrent: false, cached: false, pills: [],
                                    facts: ["HD", "EN DE"], device: "mac", languageCodes: ["en", "de"])
        check(labels.tail.map(\.id) == ["HD", "languages"], "only advertised audio codes count as languages")
        let preview = SourceBadgeSample(quality: "4K", pills: ["DV", "ATMOS 5.1"], facts: ["WEB", "13 seeders", "EN"], languages: ["en"])
        check(preview.badges.map(\.spec.id) == ["quality.4k", "range.dv", "audio.atmos", "source.web", "seeders", "languages"],
              "only admitted fields in the preview")
        check(SourceBadgeSample.partial.note == "Quality not reported", "partial preview names the missing fact")
        let privateText = "https://fixture.invalid/private?token=value"
        let untrusted = SourceBadgeSample(quality: privateText, pills: [privateText], facts: [privateText, "ZZ", "EN"])
        check(untrusted.badges.isEmpty && untrusted.spoken == "No details reported", "no private preview fallback")
        for value in [privateText, "API key value", "API-key value", "passkey abc", "person@example.invalid", "account:private",
                      "Bearer private", "secret", "b42d25362ffd4b3fa3eb3", "", "abc\naccess",
                      "Session key ABC123", "PIN 1234", "PIN1234", "Code9978", "6C9C41E6-44B7-4EEE-81FE-783D8C7909A2",
                      "Basic Zm9vOmJhcg", "Passcode 1234", "User Alice",
                      "key 9031", "Account private", "Username ABC", "Code 997812", "Seeders 34"] {
            check(SourceBadgeSample.title(value, fallback: "Source 2") == "Source 2", "unsafe title fallback")
        }
        for value in ["Lantern", "Harborline 4K", "TorBox Search", "Public TV", "Bücher"] {
            check(SourceBadgeSample.title(value, fallback: "Source 2") == value, "ordinary provider name")
        }
        let colours = fixture["colour"] as! Item
        func compare(_ look: SourceBadgeColours.Look, _ want: Item, _ name: String) {
            for (key, colour) in [("plate", look.plate), ("ink", look.ink), ("edge", look.edge)] {
                check(colour == want[key] as? String, "\(name) \(key) \(colour) expected \(want[key]!)")
            }
            check(SourceBadgeColours.contrast(look.plate, look.ink) >= 4.5, "contrast \(name)")
        }
        for vector in colours["automaticVectors"] as! [Item] {
            let accent = vector["accent"] as! String
            for glass in [false, true] {
                let palette = SourceBadgeColours(accent: accent, glass: glass, style: "tinted", tints: [:])
                let family = glass ? "glass" : "dark"
                for (category, want) in vector[family] as! [String: Item] {
                    compare(palette.look(category), want, "\(accent) \(family) \(category)")
                }
                for (category, hue) in vector["hues"] as! [String: Double] {
                    check(abs(palette.hues[category]! - hue) <= 0.05, "hue \(category)")
                }
                let plain = SourceBadgeColours(accent: accent, glass: glass, style: "plain", tints: ["audio":"#FF0000"])
                let expected = colours["plain"] as! Item
                compare(plain.look("quality"), expected["quality"] as! Item, "plain quality")
                compare(plain.look("warning"), (colours["fixed"] as! Item)["warning"] as! Item, "warning")
                check(plain.look("audio").plate == expected["plate"] as? String &&
                      plain.look("audio").ink == expected["ink"] as? String, "plain audio")
            }
        }
        for vector in colours["cachedVectors"] as! [Item] {
            let accent = vector["accent"] as! String
            let surfaces = vector["surfaces"] as! [String: Item]
            for (rest, active) in [("appleTvRest", "appleTvFocused"), ("glassRest", "glassHover")] {
                guard let regular = surfaces[rest], let highlighted = surfaces[active] else { continue }
                let palette = SourceBadgeColours(accent: accent, glass: rest == "glassRest", style: "plain", tints: [:],
                    surface: regular["surface"] as! String, highlightedSurface: (highlighted["surface"] as! String))
                compare(palette.look("cached"), regular, rest)
                compare(palette.look("cached", highlighted: true), highlighted, active)
            }
            for (name, want) in surfaces {
                let value = SourceBadgeColours.cached(accent: accent, surface: want["surface"] as! String)
                check(value.opacity == want["fillAlpha"] as? Double, "Cached opacity")
                compare(value, want, "\(name) \(accent)")
            }
        }
        for vector in colours["customVectors"] as! [Item] {
            let accent = vector["accent"] as! String
            let category = vector["category"] as! String
            let glass = vector["family"] as! String == "glass"
            let custom = vector["custom"] as! String
            let palette = SourceBadgeColours(accent: accent, glass: glass, style: "tinted", tints: [category: custom])
            if vector["ignored"] as! Bool {
                let base = SourceBadgeColours(accent: accent, glass: glass, style: "tinted", tints: [:])
                check(palette.look(category) == base.look(category), "ignore \(category)")
            } else {
                compare(palette.look(category), vector, "custom \(custom)")
                check(palette.notes[category] == vector["note"] as? String, "colour note \(custom)")
            }
        }
        let settings = fixture["settings"] as! Item
        let parsing = settings["parseVectors"] as! [String: [Item]]
        for v in parsing["badgeStyle"]! { check(SourceBadgeChoice(style: v["stored"]).style == v["value"] as? String, "style") }
        for v in parsing["badgeStyleChooserSeen"]! { check(SourceBadgeChoice(seen: v["stored"]).seen == v["value"] as? Bool, "seen") }
        for v in parsing["badgeTints"]! { check(SourceBadgeChoice(tints: v["stored"]).json == v["canonical"] as? String, "stored tint") }
        for v in (settings["chooser"] as! Item)["cases"] as! [Item] {
            let input = v["given"] as! Item, want = v["expect"] as! Item
            var choice = SourceBadgeChoice(style: input["badgeStyle"], seen: input["chooserSeen"])
            let kids = input["kidsProfile"] as! Bool
            if let answer = v["action"] as? String {
                choice.answer(answer)
                check(choice.style == want["badgeStyle"] as? String && choice.seen == want["chooserSeen"] as? Bool, v["name"] as! String)
            } else {
                let show = choice.shouldShow(rows: input["trigger"] as? String == "sourceListRowsShown" ? input["rowCount"] as! Int : 0,
                                             kids: kids, pin: input["pinPromptVisible"] as! Bool, picker: input["profilePickerVisible"] as! Bool,
                                             playback: input["playbackActive"] as! Bool)
                check(show == want["show"] as? Bool, v["name"] as! String)
            }
        }
        func choice(_ values: Item) -> SourceBadgeChoice {
            SourceBadgeChoice(style: values["badgeStyle"], seen: values["badgeStyleChooserSeen"], tints: values["badgeTints"])
        }
        let suite = "SourceBadgeTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = Set([SourceBadgeChoice.styleKey, SourceBadgeChoice.seenKey, SourceBadgeChoice.tintsKey])
        let owner = SourceBadgeChoice.ownerPrefix("account-one")
        let other = SourceBadgeChoice.ownerPrefix("account-two")
        let first = SourceBadgeViewer(profile: "main", prefix: owner, epoch: 1)
        check(SourceBadgeVisit(viewer: first, selection: 1) != SourceBadgeVisit(viewer: first, selection: 3),
              "the same viewer returning cannot inherit an earlier offer or playback badge")
        let second = SourceBadgeViewer(profile: "main", prefix: other, epoch: 2)
        let back = SourceBadgeViewer(profile: "main", prefix: owner, epoch: 3)
        check(first != second && first != back && first.key == back.key, "a stale picker cannot follow an account switch")
        check(first.prefixIfCurrent(first) == owner && first.prefixIfCurrent(second) == nil &&
              first.prefixIfCurrent(back) == nil && first.prefixIfCurrent(nil) == nil, "revalidate every file import")
        check(first.key != second.key && !first.key.contains("account-one"), "the shared owner UUID is qualified and opaque")
        SourceBadgeChoice.store(SourceBadgeChoice(style: "tinted", seen: true), profile: first.key, defaults: defaults)
        check(SourceBadgeChoice.read(second.key, defaults: defaults) == SourceBadgeChoice(), "another account gets a fresh chooser")
        SourceBadgeChoice.store(SourceBadgeChoice(style: "plain", seen: true), profile: second.key, defaults: defaults)
        let allOwners = defaults.persistentDomain(forName: suite)!
        let onlyFirst = SettingsBackup.fileDomain(allOwners, badgeOwnerPrefix: owner)
        let firstData = try SettingsBackup.encode(domain: onlyFirst, bundleID: suite, app: "Test")
        let stale = try SettingsBackup.withoutSourceBadges(firstData)
        let staleDomain = try SettingsBackup.decodeDomain(from: stale, badgeOwnerPrefix: owner)
        check(staleDomain.isEmpty, "file writer removes badge maps if the initiating account left")
        check(SettingsBackup.fileDomain(allOwners, badgeOwnerPrefix: nil).isEmpty, "unknown account excludes every badge map")
        let wrongOwner = try SettingsBackup.decodeDomain(from: firstData, badgeOwnerPrefix: other)
        check(wrongOwner.isEmpty, "restoring an unrelated backup cannot adopt a previous viewer's badge settings")
        for key in keys {
            let map = onlyFirst[key] as! Item
            check(Set(map.keys) == [first.key], "file exports only the active account")
            let merged = SettingsBackup.restoredValue(map, key: key, previous: allOwners[key], badgeOwnerPrefix: owner) as! Item
            check(merged[first.key] != nil && merged[second.key] != nil, "a file restore preserves another account")
        }
        for test in settings["profileCases"] as! [Item] {
            defaults.removePersistentDomain(forName: suite)
            let input = test["given"] as! Item, action = test["action"] as! Item, expected = test["expect"] as! Item
            let name = test["name"] as! String
            var profile = input["active"] as! String
            for (id, values) in input["profiles"] as! [String: Item] {
                SourceBadgeChoice.store(choice(values), profile: owner + id, defaults: defaults)
            }
            if let next = action["switchTo"] as? String { profile = next }
            if let update = action["set"] as? Item { SourceBadgeChoice.store(choice(update), profile: owner + profile, defaults: defaults) }
            if let id = action["delete"] as? String { SourceBadgeChoice.store(nil, profile: owner + id, defaults: defaults) }
            check(SourceBadgeChoice.read(owner + profile, defaults: defaults) == choice(expected["flat"] as! Item), name)
            let profiles = expected["profiles"] as! [String: Item]
            for (id, values) in profiles {
                check(SourceBadgeChoice.read(owner + id, defaults: defaults) == choice(values), name + " " + id)
            }
            for key in keys {
                check(Set(defaults.dictionary(forKey: key)!.keys) == Set(profiles.keys.map { owner + $0 }), name + " " + key)
            }
            var domain = defaults.persistentDomain(forName: suite)!
            check(Set(domain.keys) == keys, "only the three keys")
            domain["stremiox.diskCacheBytes"] = 123
            domain[Keychain.fallbackKeyPrefix + "test"] = "excluded"
            let exported = SettingsBackup.fileDomain(domain, badgeOwnerPrefix: owner)
            check(Set(exported.keys) == keys, "file export exclusions")
            let data = try SettingsBackup.encode(domain: exported, bundleID: suite, app: "Test")
            let synced = try SettingsBackup.decodeDomain(from: data)
            check(synced.isEmpty, "no badge profile maps in the account sync blob")
            let restored = try SettingsBackup.decodeDomain(from: data, badgeOwnerPrefix: owner)
            defaults.setPersistentDomain(restored, forName: suite)
            for (id, values) in profiles {
                check(SourceBadgeChoice.read(owner + id, defaults: defaults) == choice(values), "restored " + name + " " + id)
            }
        }
        let living = UUID().uuidString, retired = UUID().uuidString
        SourceBadgeChoice.store(SourceBadgeChoice(style: "plain", seen: true), profile: owner + living, defaults: defaults)
        SourceBadgeChoice.store(SourceBadgeChoice(style: "tinted", seen: true), profile: owner + retired, defaults: defaults)
        SourceBadgeChoice.store(SourceBadgeChoice(style: "plain", seen: true), profile: other + retired, defaults: defaults)
        let oldFile = defaults.persistentDomain(forName: suite)!
        for pass in ["remote delete", "old file restored"] {
            defaults.setPersistentDomain(oldFile, forName: suite)
            SourceBadgeChoice.removeDeleted([retired.lowercased()], prefix: owner, defaults: defaults)
            for key in keys {
                let map = defaults.dictionary(forKey: key)!
                check(map[owner + living] != nil && map[owner + retired] == nil && map[other + retired] != nil, pass + " " + key)
            }
        }
        print("Apple source badges: \(checked) checks, \(failed) failures")
        if failed > 0 { exit(1) }
    }
}
