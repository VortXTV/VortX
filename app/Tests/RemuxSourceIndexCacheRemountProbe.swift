// Remount probe for the DV remux source index cache.
//
// Driven by scripts/test-remux-source-index-cache.py, which serves a Matroska fixture from a counting
// loopback HTTP server and compiles this file together with the production
// app/Sources/Player/VortXRemuxSourceIndexCache.swift against the vendored FFmpeg frameworks.
//
// Each run performs the same mounts in ONE process, mirroring the open sequence of VortXMKVRemuxStream.run()
// (same protocol and probe options, find_stream_info, then the backward resume seek):
//   1. "cold"        a fresh mount from the start, as the first playback of a title does;
//   2. "remount"     a resume mount of the same URL at a far target, as a scrub outside the HLS window does;
//   3. "fresh"       another mount from the start that reads far enough to cross the cached byte range (the
//                    harness drops this mount's first connection mid-body to exercise libav's reconnect);
//   4. "streamed"    a mount of a source that ignores Range requests (the wrapper must pass it through);
//   5. "cold-resume" a resume mount of a URL with no cache entry, as Continue Watching starts a title.
// Strategy "direct" opens the URL through libav's own HTTP protocol (the pre-fix production path). Strategy
// "cached" opens through VortXRemuxSourceInput (the production wrapper). Every mount prints a digest of the
// packets it read so the harness can prove both strategies demux byte-identical packets, and the probe pauses
// on stdin between phases so the harness can attribute each HTTP request to the mount that issued it.

import Foundation
import Libavcodec
import Libavformat
import Libavutil

@main
struct RemuxSourceIndexCacheRemountProbe {
    static let headers = ["User-Agent": "fixture-remux-index", "X-Fixture": "remount"]
    static let avseekFlagBackward: Int32 = 1

    static func main() {
        let arguments = CommandLine.arguments
        guard arguments.count == 4, let targetSeconds = Double(arguments[3]) else {
            print("usage: probe <base-url> <direct|cached> <target-seconds>")
            exit(2)
        }
        let base = arguments[1]
        let url = base + "/fixture.mkv"
        let strategy = arguments[2]
        guard strategy == "direct" || strategy == "cached" else {
            print("unknown strategy \(strategy)")
            exit(2)
        }
        let cached = strategy == "cached"
        let key = VortXRemuxSourceInput.cacheKey(url: url, headers: headers)

        mount(url: url, cached: cached, key: key, label: "cold", seekSeconds: nil, packets: 120)
        if cached {
            // The cold mount starts a background tail warm once its index phase ends. Wait for it so the
            // remount below measures the steady state a viewer reaches seconds into playback.
            let deadline = Date().addingTimeInterval(10)
            while !VortXRemuxSourceIndexCache.shared.coversTail(forKey: key), Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            print("TAIL_WARM covered=\(VortXRemuxSourceIndexCache.shared.coversTail(forKey: key) ? 1 : 0)")
        }
        handshake("MOUNT1_DONE")
        mount(url: url, cached: cached, key: key, label: "remount", seekSeconds: targetSeconds, packets: 120)
        handshake("MOUNT2_DONE")
        mount(url: url, cached: cached, key: key, label: "fresh", seekSeconds: nil, packets: 600)
        handshake("MOUNT3_DONE")
        let streamed = base + "/streamed.mkv"
        mount(url: streamed, cached: cached, key: VortXRemuxSourceInput.cacheKey(url: streamed, headers: headers),
              label: "streamed", seekSeconds: nil, packets: 200)
        handshake("MOUNT4_DONE")
        let resume = base + "/fixture.mkv?cold-resume"
        mount(url: resume, cached: cached, key: VortXRemuxSourceInput.cacheKey(url: resume, headers: headers),
              label: "cold-resume", seekSeconds: targetSeconds, packets: 120)
        handshake("MOUNT5_DONE")
        print("PROBE_EXIT 0")
    }

    static func handshake(_ marker: String) {
        print(marker)
        fflush(stdout)
        _ = readLine()
    }

    /// The same protocol and probe options VortXMKVRemuxStream.run() hands to its open.
    static func makeOptions() -> OpaquePointer? {
        var options: OpaquePointer?
        let joined = headers.keys.sorted().map { "\($0): \(headers[$0] ?? "")" }.joined(separator: "\r\n") + "\r\n"
        av_dict_set(&options, "headers", joined, 0)
        av_dict_set(&options, "rw_timeout", "10000000", 0)
        av_dict_set(&options, "probesize", "5000000", 0)
        av_dict_set(&options, "analyzeduration", "2000000", 0)
        av_dict_set(&options, "reconnect", "1", 0)
        av_dict_set(&options, "reconnect_streamed", "1", 0)
        av_dict_set(&options, "reconnect_on_network_error", "1", 0)
        av_dict_set(&options, "reconnect_max_retries", "1", 0)
        av_dict_set(&options, "reconnect_delay_total_max", "5", 0)
        av_dict_set(&options, "reconnect_delay_max", "5", 0)
        av_dict_set(&options, "multiple_requests", "1", 0)
        return options
    }

    static func mount(
        url: String, cached: Bool, key: String, label: String, seekSeconds: Double?, packets: Int
    ) {
        var context: UnsafeMutablePointer<AVFormatContext>? = avformat_alloc_context()
        guard let allocated = context else { fail("\(label): avformat_alloc_context failed") }
        var options = makeOptions()
        var source: VortXRemuxSourceInput?
        if cached {
            source = VortXRemuxSourceInput(
                url: url,
                cacheKey: key,
                protocolOptions: options,
                interrupt: allocated.pointee.interrupt_callback)
            guard let source else { fail("\(label): wrapper allocation failed") }
            allocated.pointee.pb = source.avio
        }
        let openResult = avformat_open_input(&context, url, nil, &options)
        av_dict_free(&options)
        guard openResult == 0, let input = context else {
            source?.close()
            fail("\(label): avformat_open_input failed rc=\(openResult)")
        }
        defer {
            var closing: UnsafeMutablePointer<AVFormatContext>? = input
            avformat_close_input(&closing)
            source?.close()
        }
        let infoResult = avformat_find_stream_info(input, nil)
        guard infoResult >= 0 else { fail("\(label): find_stream_info failed rc=\(infoResult)") }
        if let seekSeconds {
            let target = Int64(seekSeconds * 1_000_000)
            let seekResult = avformat_seek_file(input, -1, Int64.min, target, target, avseekFlagBackward)
            guard seekResult >= 0 else { fail("\(label): seek failed rc=\(seekResult)") }
        }
        if let receipt = source?.finishIndexPhase() {
            print("RECEIPT \(label) \(receipt)")
        }
        guard let packet = av_packet_alloc() else { fail("\(label): av_packet_alloc failed") }
        defer {
            var freeing: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&freeing)
        }
        var digest: UInt64 = 0xcbf2_9ce4_8422_2325
        var read = 0
        while read < packets {
            let result = av_read_frame(input, packet)
            if result < 0 { break }
            let stream = Int(packet.pointee.stream_index)
            let timeBase = input.pointee.streams[stream]!.pointee.time_base
            let seconds = Double(packet.pointee.pts) * Double(timeBase.num) / Double(timeBase.den)
            digest = fold(digest, packet: packet)
            if read == 0 {
                print("FIRST_PACKET \(label) stream=\(stream) pts=\(String(format: "%.3f", seconds))")
                if label == "remount" { handshake("MOUNT2_FIRST_PACKET") }
                if label == "cold-resume" { handshake("MOUNT5_FIRST_PACKET") }
            }
            read += 1
            av_packet_unref(packet)
        }
        print("DIGEST \(label) packets=\(read) fnv=\(String(digest, radix: 16))")
    }

    static func fold(_ seed: UInt64, packet: UnsafeMutablePointer<AVPacket>) -> UInt64 {
        var digest = seed
        func mix(_ byte: UInt8) {
            digest ^= UInt64(byte)
            digest = digest &* 0x0000_0100_0000_01b3
        }
        withUnsafeBytes(of: packet.pointee.stream_index) { $0.forEach(mix) }
        withUnsafeBytes(of: packet.pointee.pts) { $0.forEach(mix) }
        withUnsafeBytes(of: packet.pointee.dts) { $0.forEach(mix) }
        withUnsafeBytes(of: packet.pointee.flags) { $0.forEach(mix) }
        if let data = packet.pointee.data, packet.pointee.size > 0 {
            UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)).forEach(mix)
        }
        return digest
    }

    static func fail(_ message: String) -> Never {
        print("PROBE_FAIL \(message)")
        fflush(stdout)
        exit(1)
    }
}
