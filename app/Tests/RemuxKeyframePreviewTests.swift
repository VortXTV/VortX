import CoreImage
import Foundation

// Run scripts/test-remux-keyframe-previews.sh. The input is a generated HEVC
// Main 10 PQ movie with a large, multi-frame fragment and no private media.
struct RemoteConfig {
    struct Snapshot { let dvRemuxWindowMiB: Int }
    static let snapshot = Snapshot(dvRemuxWindowMiB: 64)
}

enum DiagnosticsLog {
    static func log(_ tag: String, _ message: String) {}
}

@main
struct RemuxKeyframePreviewTests {
    static func main() throws {
        typealias Parser = VortXFMP4FragmentParser
        let file = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let start = file.range(of: Data("moof".utf8))!.lowerBound - 4
        let initialization = file.subdata(in: 0..<start)
        let media = file.subdata(in: start..<file.count)
        let id = Parser.videoTrackID(inInit: initialization)!
        let full = Parser.proveFirstMediaFragment(media, trackID: id, requireFirstSampleSync: true)!
        precondition(full.fragmentCount == 1 && full.sampleCount > 1 && full.firstSampleBytes.count > 65_536)

        var offset = 0
        let frame = Parser.previewKeyframe(initialization: initialization, segmentLength: full.mediaEnd) { size in
            defer { offset += size }
            return media.subdata(in: offset..<(offset + size))
        }!
        precondition(frame.sample == full.firstSampleBytes && offset < full.mediaEnd / 2)
        let image = RemuxPreviewDecoder.image(configuration: frame.configuration, sample: frame.sample)!
        precondition(image.extent.width == 1280 && image.extent.height == 720)
        let thumbnail = image.transformed(by: CGAffineTransform(scaleX: 0.375, y: 0.375))
        let context = CIContext(options: [.useSoftwareRenderer: true])
        precondition(context.createCGImage(thumbnail, from: thumbnail.extent)?.width == 480)
        print("PASS retained PQ base picture, \(offset) bytes read of \(full.mediaEnd)")

        let prefix = Data(media.prefix(65_536))
        let payload = media.range(of: Data("mdat".utf8))!.upperBound
        let range = Parser.previewSampleRange(inPrefix: prefix, trackID: id, segmentLength: full.mediaEnd)!
        precondition(range.upperBound == offset && range.lowerBound >= payload)
        for length in [0, 1, 7, 8, payload - 1] {
            precondition(Parser.previewSampleRange(inPrefix: Data(prefix.prefix(length)), trackID: id,
                                                   segmentLength: full.mediaEnd) == nil)
        }
        precondition(Parser.previewSampleRange(inPrefix: prefix, trackID: id + 1, segmentLength: full.mediaEnd) == nil)
        precondition(Parser.previewSampleRange(inPrefix: prefix, trackID: id, segmentLength: full.mediaEnd - 1) == nil)
        precondition(Parser.proveFirstMediaFragment(prefix, trackID: id, requireFirstSampleSync: true) == nil)
        precondition(Parser.previewKeyframe(initialization: initialization, segmentLength: full.mediaEnd,
                                            read: { _ in throw CocoaError(.fileReadUnknown) }) == nil)
        var reads = 0
        let truncated = Parser.previewKeyframe(initialization: initialization, segmentLength: full.mediaEnd) { _ in
            reads += 1
            return reads == 1 ? prefix : Data()
        }
        precondition(truncated == nil && reads == 2)
        var corrupt = prefix
        corrupt.replaceSubrange(payload - 8..<payload - 4, with: [0, 0, 0, 8])
        precondition(Parser.previewSampleRange(inPrefix: corrupt, trackID: id, segmentLength: full.mediaEnd) == nil)
        precondition(RemuxPreviewDecoder.image(configuration: Data(), sample: frame.sample) == nil)
        precondition(RemuxPreviewDecoder.image(configuration: frame.configuration, sample: Data(frame.sample.dropLast())) == nil)
        // A synthetic RPU must not be passed to the independent base decoder.
        let rpu = Data([0, 0, 0, 3, 124, 1, 128])
        precondition(RemuxPreviewDecoder.image(configuration: frame.configuration, sample: frame.sample + rpu) != nil)
        precondition(RemuxPreviewDecoder.image(configuration: frame.configuration, sample: rpu) == nil)
        print("PASS EOF publication, invalid ranges, short reads, malformed samples and metadata isolation")
    }
}
