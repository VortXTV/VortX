// Offline renderer for the actual shared row, using the same signatures as the platform view checks.
import SwiftUI

@main @MainActor
enum LiveGuideRenderingTests {
    static func main() {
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
