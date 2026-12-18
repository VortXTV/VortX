import Foundation

@main
struct ServerEditionHistoryTests {
    @MainActor static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let viewer = ServerEditionHistory.viewer(account: "account-one", profile: "owner")
        let video = ServerEditionHistory.video(type: "series", library: "show", id: "video", season: 1, episode: 2)
        let firstFile = String(repeating: "a", count: 64), secondFile = String(repeating: "b", count: 64)
        let first = ServerEditionHistory(directory: directory)
        precondition(first.grant(for: viewer) == nil)
        precondition(first.setEnabled(true, for: viewer))
        let ticket = first.ticket(viewer: viewer, video: video, file: firstFile)!
        let point = ServerEditionHistory.Point(offset: 20321, duration: 100000, updated: 11)
        precondition(!first.record(ticket, position: 20321, duration: 100000, before: 11, point: point))
        precondition(!first.record(ticket, position: 20322, duration: 100000, before: 10, point: point))
        precondition(first.record(ticket, position: 20321, duration: 100000, before: 10, point: point))
        let next = ServerEditionHistory(directory: directory)
        let current = next.ticket(viewer: viewer, video: video, file: firstFile)!
        precondition(next.saved(current) == point)
        precondition(next.saved(next.ticket(viewer: viewer, video: video, file: secondFile)!) == nil)
        precondition(next.grant(for: ServerEditionHistory.viewer(account: "account-two", profile: "owner")) == nil)
        precondition(next.grant(for: ServerEditionHistory.viewer(account: "account-one", profile: "kid")) == nil)
        let otherVideo = ServerEditionHistory.video(type: "series", library: "show", id: "video", season: 1, episode: 3)
        precondition(next.saved(next.ticket(viewer: viewer, video: otherVideo, file: firstFile)!) == nil)
        precondition(next.preferred(viewer: viewer, video: video, files: [secondFile, firstFile]) == .match(1))
        precondition(next.preferred(viewer: viewer, video: video, files: [firstFile, firstFile]) == .unavailable)
        precondition(next.preferred(viewer: viewer, video: video, files: [secondFile, nil]) == .unavailable)
        let bytes = try Data(contentsOf: directory.appendingPathComponent(viewer))
        for raw in ["account-one", "owner", "show", "video", firstFile] {
            precondition(!String(decoding: bytes, as: UTF8.self).contains(raw))
        }
        precondition(next.setEnabled(false, for: viewer) && next.setEnabled(true, for: viewer))
        precondition(!next.record(current, position: 20321, duration: 100000, before: 10, point: point))
        precondition(next.saved(current) == nil)
        let renewed = next.ticket(viewer: viewer, video: video, file: firstFile)!
        precondition(next.record(renewed, position: 20321, duration: 100000, before: 10, point: point))
        precondition(!next.record(renewed, position: 100000, duration: 100000, before: 11, point: nil))
        precondition(next.saved(renewed) == nil)
        try Data("{}".utf8).write(to: directory.appendingPathComponent(viewer))
        precondition(ServerEditionHistory(directory: directory).grant(for: viewer) == nil)
        print("PASS fresh process, exact edition, profile and episode isolation, stale grant, malformed and finished progress")
    }
}
