import Foundation

@main
enum SourceBadgePackTests {
    static func main() async throws {
        var checks = 0
        func check(_ condition: Bool, _ label: String) {
            precondition(condition, label)
            checks += 1
        }
        let wire = ##"{"version":1,"style":"tinted","order":["audio","size","quality","range","sourceType","codec","direct","seeders","languages"],"hidden":["range"],"tints":{"audio":"#e9ac55"}}"##
        func decode(_ text: String) throws -> SourceBadgePack {
            try .decode(Data(text.utf8))
        }
        let pack = try decode(wire)
        check(pack.choice.style == "tinted" && pack.choice.seen && pack.choice.tints == ["audio": "#E9AC55"], "choice")
        check(pack.layout.order.first == "audio" && pack.layout.hidden == ["range"], "layout")
        check(try decode(pack.json) == pack, "interoperable round trip")
        check(Set((try JSONSerialization.jsonObject(with: Data(pack.json.utf8)) as! [String: Any]).keys)
              == ["version", "order", "style", "hidden", "tints"], "no profile, filename or transport in export")
        for (from, to) in [
            (#""version":1"#, #""version":true"#), (#""version":1"#, #""version":2"#),
            (#""version":1"#, #""version":1.0"#), (#""version":1"#, #""version":1,"version":1"#),
            (#""version":1"#, #""version":1,"rules":[] "#), (#""style":"tinted","#, ""),
            ("tinted", "unknown"), (#""size","quality""#, #""size","size""#),
            (#""seeders","#, ""), (#""direct""#, #""cached""#),
            (#"["range"]"#, #"["range","range"]"#), (#"["range"]"#, #"["warning"]"#),
            ("#e9ac55", "#fff"), ("#e9ac55", "#aabbccdd"), ("#e9ac55", "#ABCDeZ"),
            (##""audio":"#e9ac55""##, ##""cached":"#e9ac55""##), (##""audio":"#e9ac55""##, #""audio":123"#),
            (##""audio":"#e9ac55""##, ##""audio":"#e9ac55","audio":"#123123""##),
            (##""audio":"#e9ac55""##, ##""audio":"#e9ac55","codec":"bad""##)
        ] {
            let bad = wire.replacingOccurrences(of: from, with: to)
            check((try? decode(bad)) == nil, "reject invalid \(to)")
        }
        let bounded = wire + String(repeating: " ", count: 65_536 - wire.utf8.count)
        check(try decode(bounded) == pack, "accept exactly 64 KiB")
        check((try? decode(bounded + " ")) == nil, "reject oversized import")
        check((try? decode(wire + "x")) == nil && (try? decode("[]")) == nil, "malformed JSON")
        let sample = SourceBadgeSample(quality: "4K", pills: ["DV", "HDR", "ATMOS 7.1"],
                                       facts: ["WEB", "HEVC", "8.3 GB", "EN FR"], cached: true, languages: ["en", "fr"])
        let projected = sample.applying(pack.layout)
        check(projected.badges.map(\.spec.id) == ["cached.cached", "audio.atmos", "size", "quality.4k", "source.web", "codec.hevc", "languages"],
              "preview and player use user order and retain status")
        check(projected.spoken.contains("7.1") && !projected.spoken.contains("Dolby Vision"), "spoken visibility")
        var layout = pack.layout
        layout.toggle("range")
        check(sample.applying(layout).badges.filter { $0.spec.category == "range" }.map(\.spec.id) == ["range.dv", "range.hdr"],
              "stable order within a category")
        layout.move("audio", by: -1)
        layout.move("languages", by: 1)
        check(layout.order == pack.layout.order, "stop at ends")
        layout.move("size", by: -1)
        check(layout.order.prefix(2) == ["size", "audio"], "move earlier")
        layout.move("size", by: 1)
        check(layout.order == pack.layout.order, "move later")
        for key in SourceBadgeChoice.categories + ["cached", "warning"] { layout.toggle(key) }
        check(layout.hidden == Set(SourceBadgeChoice.categories), "protected labels cannot be hidden")
        let safeguarded = SourceBadgeSample(quality: "720p", pills: ["CAM"], facts: [], cached: true).applying(layout)
        check(safeguarded.badges.map(\.spec.id) == ["cached.cached", "warning.cam"] && safeguarded.note == nil, "always show warnings")
        check(SourceBadgeSample.example.applying(layout).badges.isEmpty && SourceBadgeSample.example.applying(layout).note == nil,
              "hidden does not mean missing")
        for device in ["mac", "iPhone", "iPhoneCompactLabels", "appleTv", "appleTvCompact"] {
            let row = SourceBadgeRow(quality: "4K", addon: "Provider", torrent: true, cached: true,
                pills: ["DV", "CAM"], facts: ["WEB", "HEVC", "8.3 GB"], device: device, release: "Unavailable", layout: pack.layout)
            check((row.head + row.tail).map(\.id) == ["addon", "torrent", "cached.cached", "release", "warning.cam",
                "size", "quality.4k", "source.web", "codec.hevc"], "protected labels and reordering on \(device)")
            let hidden = SourceBadgeRow(quality: "4K", addon: "4K", torrent: false, cached: false,
                pills: ["DV", "CAM"], facts: ["WEB"], device: device, layout: layout)
            check((hidden.head + hidden.tail).map(\.id) == ["addon", "warning.cam"], "keep provider name with quality hidden")
        }
        check(SourceBadgeLayout.preset(.all) == SourceBadgeLayout(), "all")
        check(SourceBadgeLayout.preset(.essentials).hidden == ["sourceType", "codec", "direct", "seeders"], "essentials")
        check(SourceBadgeLayout.preset(.technical).order.prefix(2) == ["quality", "codec"], "technical")
        let foreign = ##"{"filters":[{"name":"Audio","tagColor":"#abcdef","isEnabled":true,"pattern":"(a+)+$"},{"name":"HDR","isEnabled":false},{"name":"Badge from elsewhere","isEnabled":true,"image":"ignored"}]}"##
        let projection = try SourceBadgePack.preview(Data(foreign.utf8))
        check(projection.mapped == 2 && projection.ignored == 1 && projection.pack.layout.order.prefix(2) == ["audio","range"],
              "preview only known categories")
        check(projection.pack.layout.hidden == ["range"] && projection.pack.choice.tints == ["audio":"#ABCDEF"] &&
              !projection.pack.json.contains("pattern") && !projection.pack.json.contains("ignored"), "never retain patterns or artwork")
        for bad in [#"{"filters":[{"name":"unknown","isEnabled":true}]}"#, #"{"filters":[{"name":"audio","isEnabled":1}]}"#,
                    #"{"version":9,"filters":[{"name":"audio","isEnabled":true}]}"#,
                    #"{"filters":[{"name":"audio","isEnabled":true,"tagColor":"bad"}]}"#] {
            check((try? SourceBadgePack.preview(Data(bad.utf8))) == nil, "reject malformed or unsupported projection")
        }
        let suite = "SourceBadgePackTests." + UUID().uuidString
        let storage = UserDefaults(suiteName: suite)!
        defer { storage.removePersistentDomain(forName: suite) }
        let id = UUID().uuidString
        func visit(_ owner: String, _ profile: String, _ epoch: UInt64 = 1, _ selection: UInt64 = 1) -> SourceBadgeVisit {
            SourceBadgeVisit(viewer: SourceBadgeViewer(profile: profile, prefix: SourceBadgeChoice.ownerPrefix(owner), epoch: epoch),
                             selection: selection)
        }
        let first = visit("one", id), other = visit("two", id), second = visit("one", UUID().uuidString)
        func save(_ value: SourceBadgePack?, _ prior: SourceBadgePack?, _ visit: SourceBadgeVisit,
                  _ active: SourceBadgeVisit?) -> Bool {
            SourceBadgePack.replace(value, expected: prior, visit: visit, current: active, defaults: storage)
        }
        check(save(pack, nil, first, first), "first save")
        check(SourceBadgePack.read(first.viewer.key, defaults: UserDefaults(suiteName: suite)!) == pack, "reload")
        check(SourceBadgePack.read(other.viewer.key, defaults: storage) == nil &&
              SourceBadgePack.read(second.viewer.key, defaults: storage) == nil, "owner and profile partition")
        for changed in [nil, other, second, visit("one", id, 2), visit("one", id, 1, 2)] {
            check(!save(nil, pack, first, changed), "stale visit or picker cannot save")
        }
        check(!save(nil, nil, first, first), "stale editor cannot overwrite a newer pack")
        check(SourceBadgeChoice.read(first.viewer.key, defaults: storage) == SourceBadgeChoice(), "no synced field edits")
        let domain = storage.persistentDomain(forName: suite)!
        check(domain.count == 1 && SettingsBackup.fileDomain(domain, badgeOwnerPrefix: first.viewer.prefix).isEmpty &&
              SettingsBackup.fileDomain(domain, badgeOwnerPrefix: nil).isEmpty, "no backup or sync leakage")
        check(save(pack, nil, other, other) && save(pack, nil, second, second), "independent saves")
        SourceBadgeChoice.removeDeleted([id.lowercased()], prefix: first.viewer.prefix, defaults: storage)
        check(SourceBadgePack.read(first.viewer.key, defaults: storage) == nil &&
              SourceBadgePack.read(other.viewer.key, defaults: storage) == pack, "tombstone scoped to owner")
        SourceBadgeChoice.store(nil, profile: second.viewer.key, defaults: storage)
        check(SourceBadgePack.read(second.viewer.key, defaults: storage) == nil, "local deletion")
        check(save(nil, pack, other, other) && SourceBadgePack.read(other.viewer.key, defaults: storage) == nil, "reset")
        print("SourceBadgePackTests: \(checks) checks passed")
    }
}
