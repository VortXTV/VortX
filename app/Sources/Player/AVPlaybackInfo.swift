import AVFoundation
import Foundation

/// Data from a single enabled track. A format list may contain alternate
/// encodings, so only display fields shared by every description.
enum AVPlaybackInfo {
    struct Format {
        var videoCodec: String?
        var frameRate: Double?
        var range: PlaybackMetadataFacts.DynamicRange = .unknown
        var audioCodec: String?
        var channels: Int?
        var sampleRate: Double?
        var layout: String?
        var sourceAudioIndex: Int?

        mutating func readVideo(_ formats: [CMFormatDescription]) {
            videoCodec = common(formats.map { fourCC(CMFormatDescriptionGetMediaSubType($0)) })
            let transfers = formats.map { format in
                CMFormatDescriptionGetExtension(format,
                    extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
            }
            if common(transfers) == kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String {
                range = .sdr
            }
        }

        mutating func readAudio(_ formats: [CMFormatDescription]) {
            audioCodec = common(formats.map { fourCC(CMFormatDescriptionGetMediaSubType($0)) })
            let descriptions = formats.map { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
            channels = common(descriptions.map { $0.map { Int($0.mChannelsPerFrame) } })
            sampleRate = common(descriptions.map { $0?.mSampleRate })
            layout = common(formats.map { format -> String? in
                var size = 0
                guard let layout = CMAudioFormatDescriptionGetChannelLayout(format, sizeOut: &size),
                      size >= MemoryLayout<AudioChannelLayoutTag>.size else { return nil }
                switch layout.pointee.mChannelLayoutTag {
                case kAudioChannelLayoutTag_Mono: return "mono"
                case kAudioChannelLayoutTag_Stereo: return "stereo"
                case kAudioChannelLayoutTag_MPEG_5_1_A, kAudioChannelLayoutTag_MPEG_5_1_B,
                     kAudioChannelLayoutTag_MPEG_5_1_C, kAudioChannelLayoutTag_MPEG_5_1_D: return "5.1"
                case kAudioChannelLayoutTag_MPEG_7_1_A, kAudioChannelLayoutTag_MPEG_7_1_B,
                     kAudioChannelLayoutTag_MPEG_7_1_C: return "7.1"
                default: return nil
                }
            })
        }
    }

    static func fourCC(_ code: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    static func common<T: Equatable>(_ values: [T?]) -> T? {
        guard let first = values.first ?? nil, values.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    static func bufferAhead(at time: Double, ranges: [(Double, Double)]) -> Double? {
        guard time.isFinite else { return nil }
        return ranges.compactMap { start, end in
            start.isFinite && end.isFinite && start <= time && time <= end ? end - time : nil
        }.max()
    }

    static func sum(_ counts: [Int]) -> Int? {
        guard !counts.isEmpty else { return nil }
        var total = 0
        for count in counts {
            let result = total.addingReportingOverflow(count)
            guard count >= 0, !result.overflow else { return nil }
            total = result.partialValue
        }
        return total
    }
}
