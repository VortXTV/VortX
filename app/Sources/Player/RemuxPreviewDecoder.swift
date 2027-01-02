import CoreImage
import CoreMedia
import Foundation
import VideoToolbox
import os

/// Decode on the preview queue. The caller must verify Dolby Vision base-layer compatibility
/// before extraction. hvcC describes HEVC, not the Dolby Vision profile in dvcC or dvvC.
nonisolated enum RemuxPreviewDecoder {
    static func image(configuration: Data, sample: Data) -> CIImage? {
        guard (23...262_144).contains(configuration.count), (4...16_777_216).contains(sample.count),
              let (format, width) = configuration.withUnsafeBytes({ formatDescription($0) }) else { return nil }
        let size = format.dimensions
        guard size.width > 0, size.height > 0, size.width <= 4096, size.height <= 4096,
              size.width * size.height <= 4096 * 2304,
              let frame = sample.withUnsafeBytes({ picture($0, prefix: width, format: format) }) else { return nil }

        var decoder: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
                decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil,
                decompressionSessionOut: &decoder) == noErr, let decoder else { return nil }
        defer { VTDecompressionSessionInvalidate(decoder) }
        // With both async decode and temporal reordering off, the callback completes before return.
        let output = OSAllocatedUnfairLock<CIImage?>(initialState: nil)
        let result = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: frame, flags: [],
                                                        infoFlagsOut: nil) { status, flags, buffer, _, _ in
            guard status == noErr, !flags.contains(.frameDropped), let buffer else { return }
            let image = CIImage(cvPixelBuffer: buffer)
            output.withLock { $0 = image }
        }
        return result == noErr ? output.withLock { $0 } : nil
    }

    private static func formatDescription(_ bytes: UnsafeRawBufferPointer) -> (CMVideoFormatDescription, Int)? {
        let width = Int(bytes[21] & 3) + 1
        guard bytes[0] == 1, width != 3 else { return nil }
        var input = Reader(bytes: bytes, offset: 23)
        var sets = [Data]()
        var seen = Set<Int>()
        for _ in 0..<bytes[22] {
            guard let header = input.number(1), let count = input.number(2), count <= 64 else { return nil }
            for _ in 0..<count {
                guard let nalu = input.nal(2), nalu.type == header & 63 else { return nil }
                if nalu.base && (32...34).contains(nalu.type) {
                    guard seen.insert(nalu.type).inserted else { return nil }
                    sets.append(Data(bytes[nalu.range]))
                }
            }
        }
        guard input.offset == bytes.count, sets.count == 3,
              let format = try? CMVideoFormatDescription(hevcParameterSets: sets, nalUnitHeaderLength: width)
        else { return nil }
        return (format, width)
    }

    private static func picture(_ bytes: UnsafeRawBufferPointer, prefix: Int,
                                format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var input = Reader(bytes: bytes, offset: 0)
        var slices = [Range<Int>]()
        var size = 0
        var pictureType: Int?
        var count = 0
        while input.offset < bytes.count {
            let start = input.offset
            count += 1
            guard count <= 512, let nalu = input.nal(prefix) else { return nil }
            // Only base-layer random access slices. Leave RPU, enhancement data and in-band
            // parameter sets out of the sample so they cannot change the validated format.
            guard nalu.base, nalu.type < 32 else { continue }
            let first = bytes[nalu.range.lowerBound + 2] & 128 != 0
            guard (16...21).contains(nalu.type), first == slices.isEmpty,
                  pictureType == nil || pictureType == nalu.type else { return nil }
            pictureType = nalu.type
            slices.append(start..<input.offset)
            size += input.offset - start
        }
        guard size > 0, let source = bytes.baseAddress, let block = try? CMBlockBuffer(length: size) else { return nil }
        var offset = 0
        for range in slices {
            guard CMBlockBufferReplaceDataBytes(with: source.advanced(by: range.lowerBound), blockBuffer: block,
                offsetIntoDestination: offset, dataLength: range.count) == noErr else { return nil }
            offset += range.count
        }
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        return try? CMSampleBuffer(dataBuffer: block, formatDescription: format, numSamples: 1,
                                   sampleTimings: [timing], sampleSizes: [size])
    }

    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        var offset: Int

        mutating func number(_ width: Int) -> Int? {
            guard width <= bytes.count - offset else { return nil }
            var value = 0
            for _ in 0..<width {
                value = (value << 8) | Int(bytes[offset])
                offset += 1
            }
            return value
        }

        mutating func nal(_ prefix: Int) -> (type: Int, base: Bool, range: Range<Int>)? {
            guard let size = number(prefix), size >= 3, size <= bytes.count - offset else { return nil }
            let start = offset
            let first = bytes[start], second = bytes[start + 1]
            guard first & 128 == 0, second & 7 != 0 else { return nil }
            offset += size
            return (Int(first >> 1), first & 1 == 0 && second & 248 == 0, start..<offset)
        }
    }
}
