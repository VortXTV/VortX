import Foundation

@main enum AppleTripDurationTests {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let file = root.appendingPathComponent(UUID().uuidString + ".wav")
        let alias = root.appendingPathComponent(UUID().uuidString + ".wav")
        defer {
            try? FileManager.default.removeItem(at: alias)
            try? FileManager.default.removeItem(at: file)
        }
        // One second of generated silence in a local PCM container.
        var bytes = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
        }
        append(UInt32(16_036))
        bytes.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(8_000))
        append(UInt32(16_000))
        append(UInt16(2))
        append(UInt16(16))
        bytes.append(contentsOf: "data".utf8)
        append(UInt32(16_000))
        bytes.append(Data(repeating: 0, count: 16_000))
        try bytes.write(to: file, options: .atomic)
        let measured = await DownloadTripDuration.read(file)
        precondition(measured == 1_000)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        let linked = await DownloadTripDuration.read(alias)
        let remote = await DownloadTripDuration.read(URL(string: "https://invalid.example/movie.mp4")!)
        let directory = await DownloadTripDuration.read(root)
        precondition(linked == nil && remote == nil && directory == nil)
        try Data().write(to: file)
        let empty = await DownloadTripDuration.read(file)
        precondition(empty == nil)
        let task = Task { () -> UInt64? in
            withUnsafeCurrentTask { $0?.cancel() }
            return await DownloadTripDuration.read(file)
        }
        let cancelled = await task.value
        precondition(cancelled == nil)
        print("PASS bounded local metadata reads reject non-files, remote locators, aliases, empty files and cancellation")
    }
}
