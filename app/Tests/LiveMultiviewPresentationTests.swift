import Foundation
import SwiftUI

@main
@MainActor
struct LiveMultiviewPresentationTests {
    static func main() {
        var checks = 0
        func check(_ result: Bool, line: Int = #line) {
            precondition(result, "Failed at line \(line)")
            checks += 1
        }
        func channel(_ id: String, _ name: String, _ type: String = "tv") -> CoreMeta {
            try! JSONDecoder().decode(CoreMeta.self, from: JSONSerialization.data(withJSONObject:
                ["id":id, "name":name, "type":type]))
        }
        let first = "https://north.example/private/manifest.json"
        let second = "https://south.example/elsewhere/manifest.json"
        let insecure = "http://insecure.example/manifest.json"
        func row(_ base: String, _ items: [CoreMeta]) -> CoreBoardRow {
            .init(id: "\(base)|tv|all", title: "Regional", type: "tv", items: items, engineIndex: 0)
        }
        let rows = [row(first, [channel("abc", "North"), channel("other", "Sport", "event"),
                                channel("def", "North 3:0"), channel("bad?", "Malformed")]),
                    row(second, [channel("abc", "South"), channel("xyz", "https://private.example/token")]),
                    row(insecure, [channel("abc", "Other")])]
        let board = LiveStationBoard(rows)
        let addons = [first, second, insecure].map { base in
            CoreDescriptor(manifest: .init(name: "Channels", catalogs: [.init(type: "tv", id: "all")]), transportUrl: base)
        }
        func choices(_ subject: LiveStationBoard, hidden: Set<String> = [], disabled: Set<String> = []) -> LiveMultiviewChoices {
            LiveMultiviewChoices(.init(board: subject, installed: addons, hidden: hidden, disabled: disabled))
        }
        let all = choices(board)
        func refused(_ fields: [String: Any], recording: Bool = false, single: Bool = false) -> Bool {
            var meta: [String: Any] = ["id": "abc", "type": "tv", "name": "North"]
            for (key, value) in fields { meta[key] = value }
            let listing = try! JSONDecoder().decode(CoreMeta.self, from: JSONSerialization.data(withJSONObject: meta))
            let keys = LiveViewerLease.refusedChannels(in: rows + [row(first, [listing])],
                                                        recording: recording, region: "GB", single: single)
            check(!keys.contains(board.channels[4].key))
            return keys.contains(board.channels[0].key)
        }
        for fields in [["blocked": true], ["restricted": true], ["visible": false], ["regionBlocked": true],
                       ["availableInRegion": false], ["available": false], ["private": true], ["isPrivate": true],
                       ["geoBlocked": true], ["hidden": true], ["unreleased": true], ["isLive": false],
                       ["encrypted": true], ["drm": true], ["protected": true]] {
            check(refused(fields))
            check(refused(["behaviorHints": fields]))
            check(refused(fields, recording: true))
            check(refused(fields, single: true))
        }
        for field in ["recordable", "allowRecording"] {
            check(!refused([field: false]))
            check(refused([field: false], recording: true))
            check(refused(["behaviorHints": [field: false]], recording: true))
            check(!refused(["behaviorHints": [field: true]], recording: true))
        }
        for field in ["canPlay", "allowPlayback"] {
            for gate in ["rights", "permissions", "behaviorHints"] {
                check(refused([gate: [field: false]]))
                check(!refused([gate: [field: true]]))
                check(refused([gate: [field: false]], recording: true))
            }
            check(refused([field: false]))
        }
        for (field, denied) in [("recordable", false), ("allowRecording", false), ("canRecord", false),
                                 ("recordingAllowed", false), ("allowTimeShift", false), ("allowTimeshift", false),
                                 ("noRecord", true), ("noRecording", true)] {
            for gate in ["rights", "permissions", "behaviorHints"] {
                check(!refused([gate: [field: denied]]))
                check(refused([gate: [field: denied]], recording: true))
                check(refused(["behaviorHints": [gate: [field: denied]]], recording: true))
                check(!refused([gate: [field: !denied]], recording: true))
            }
            check(refused([field: denied], recording: true))
            check(!refused([field: denied]))
        }
        check(refused(["rights": ["drm": true]]))
        check(refused(["permissions": ["allowMultiview": false]]))
        check(!refused(["permissions": ["allowMultiview": false]], recording: true))
        check(refused(["allowMultiview": false]))
        check(!refused(["allowMultiview": false], single: true))
        check(!refused(["permissions": ["allowMultiview": false, "allowRecording": false]], single: true))
        check(refused(["permissions": ["allowPlayback": false]], single: true))
        check(refused(["blockedRegions": ["GB"]], single: true))
        check(refused(["links": [["category": "CanPlay", "name": "false"]]], single: true))
        check(!refused(["allowMultiview": false], recording: true))
        check(refused(["behaviorHints": ["allowMultiview": false]]))
        check(!refused(["allowMultiview": false, "canRecord": false], single: true))
        check(!refused(["permissions": ["allowMultiview": false, "canRecord": false]], single: true))
        check(refused(["permissions": ["canPlay": false]], single: true))
        check(refused(["allowedRegions": ["FR"]], single: true))
        check(refused(["links": [["category": "private", "name": "yes"]]], single: true))
        check(refused(["blocked": "unknown"]))
        check(refused(["behaviorHints": ["available": "unknown"]]))
        check(refused(["behaviorHints": ["hasScheduledVideos": true, "isLive": true, "restricted": true]]))
        check(!refused(["behaviorHints": ["hasScheduledVideos": true, "isLive": true]]))
        check(!refused(["hasScheduledVideos": false]))
        check(refused(["allowedRegions": ["FR", "US"]]))
        check(refused(["behaviorHints": ["blockedRegions": ["GB"]]]))
        check(!refused(["behaviorHints": ["allowedRegions": ["gb"]]]))
        check(refused(["links": [["category": "Restricted", "name": "true"]]]))
        check(refused(["links": [["category": "recordable", "name": "false"]]], recording: true))
        func limits(_ input: String) -> CoreMeta {
            let json = "{\"id\":\"abc\",\"type\":\"tv\",\"name\":\"North\",\(input)}"
            return try! JSONDecoder().decode(CoreMeta.self, from: Data(json.utf8))
        }
        let maximum = limits(#""max_connections":"4""#)
        let busy = limits(#""user_info":{"active_cons":"2"}"#)
        let hinted = limits(#""behaviorHints":{"maxStreams":3}"#)
        let rules = LiveViewerLease.allowances(in: [row(first, [maximum, busy, hinted]), row(second, [maximum])],
                                              installed: addons)
        check(rules[board.channels[0].key]?.remaining == 1)
        check(rules[board.channels[4].key]?.remaining == 4)
        check(limits(#""maxConnections":false"#).liveAllowance.remaining == 0)
        check(limits(#""activeConnections":2,"user_info":{"max_connections":"2"}"#).liveAllowance.remaining == 0)
        check(limits(#""user_info":{"max_connections":3,"active_cons":"2"}"#).liveAllowance.remaining == 1)
        check(limits(#""streamLimit":3,"behaviorHints":{"maxConcurrentStreams":2}"#).liveAllowance.remaining == 2)
        check(limits(#""behaviorHints":{"user_info":{"max_connections":"3"},"active_cons":1}"#).liveAllowance.remaining == 2)
        let provider = try! JSONDecoder().decode(CoreMeta.LiveAllowance.self, from: Data(
            #"{"maxConnections":4,"manifest":{"behaviorHints":{"maxStreams":3},"user_info":{"active_cons":"1"}}}"#.utf8))
        check(provider.remaining == 2)
        let nullHints = try! JSONDecoder().decode(CoreMeta.LiveAllowance.self,
            from: Data(#"{"manifest":{"behaviorHints":null,"catalogs":[{"id":"main","name":null}]}}"#.utf8))
        check(nullHints.remaining == nil)
        let blockedSource = CoreDescriptor(manifest: .init(name: "Real-Debrid", catalogs: [.init(type: "tv", id: "all")]),
                                           transportUrl: first)
        let filtered = LiveViewerLease.allowances(in: rows, installed: [blockedSource, addons[1]])
        check(filtered[board.channels[0].key]?.remaining == 0)
        check(filtered[board.channels[4].key]?.remaining != 0)
        check(all.entries.count == 4)
        check(all.entries[0].id != all.entries[2].id)
        check(all.entries[0].title == "North" && all.entries[2].title == "South")
        check(!all.entries[1].title.contains("3:0") && !all.entries[3].title.contains("private"))
        check(all.entries.allSatisfy { !$0.subtitle.contains("private") && !$0.subtitle.contains("example") })
        check(all.search("sOuTh", excluding: []).count == 1)
        check(all.search("South", excluding: [all.entries[2].id]).isEmpty)
        check(all.search("private", excluding: []).isEmpty)
        check(choices(board, hidden: [rows[0].id]).entries.count == 2)
        check(choices(board, disabled: [ProfileAddonPreferencesPolicy.identity(second)]).entries.count == 2)
        var layout = LiveChannelLayout()
        layout.toggleGroup(board.rows[0].id)
        check(choices(board.applying([LiveGuideChannel.digest(first): layout])).entries.count == 2)
        check(choices(LiveStationBoard([row(first, [channel("abc","A"), channel("abc","B")])])).entries.isEmpty)

        for size in [CGSize(width: 320, height: 370), CGSize(width: 720, height: 200),
                     CGSize(width: 768, height: 700), CGSize(width: 1280, height: 680),
                     CGSize(width: 1920, height: 800)] {
            for count in [2, 4] {
                for index in 0..<count {
                    let initial = LiveMultiviewLayout.frames(size: size, count: count, selected: index, large: false)
                    let resized = LiveMultiviewLayout.frames(size: size, count: count, selected: index, large: true)
                    check(initial.count == count && resized.count == count)
                    for frames in [initial, resized] {
                        check(frames.allSatisfy { $0.width >= 44 && $0.height >= 44 && CGRect(origin: .zero, size: size).contains($0) })
                        check(frames.indices.allSatisfy { a in frames.indices.allSatisfy { b in a == b || !frames[a].intersects(frames[b]) } })
                    }
                    check(resized[index].width * resized[index].height > initial[index].width * initial[index].height)
                }
            }
        }

        let noPlayback = LiveMultiviewSession(current: { true }, hardware: { 4 }) { _ in fatalError("Passive load") }
        check(noPlayback.setCount(4))
        for color in [ColorScheme.dark, .light] {
            let renderer = ImageRenderer(content: LiveMultiviewGrid(session: noPlayback, choices: all, large: false,
                choose: { _ in fatalError("Focus started playback") })
                .frame(width: 800, height: 450).environment(\.colorScheme, color))
            check(renderer.cgImage?.width == 800 && renderer.cgImage?.height == 450)
        }
        check(noPlayback.active == 0 && !FullscreenPlaybackGate.shared.playerActive)
        print("Multiview presentation passed \(checks) checks")
    }
}
