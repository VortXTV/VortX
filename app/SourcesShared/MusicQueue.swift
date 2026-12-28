import AVFoundation
import AudioToolbox
import Combine
import Foundation

/// Only the current selection is read. The player receives bytes, never a locator.
struct MusicTrack: Identifiable, Sendable {
    static let maxCount = 100
    static let maxBytes = 64 * 1024 * 1024
    let id = UUID()
    let name: String
    var title: String?
    let load: @Sendable () async throws -> Data
    var label: String { title ?? name }

    #if !os(tvOS)
    static func picked(_ url: URL) -> Self? {
        guard url.isFileURL, url.host?.isEmpty != false, url.query == nil, url.fragment == nil,
              ["aac", "aif", "aiff", "caf", "flac", "m4a", "mp3", "wav"].contains(url.pathExtension.lowercased())
        else { return nil }
        return Self(name: url.lastPathComponent) {
            try Task.checkCancellation()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let facts = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .volumeIsLocalKey,
                                                        .ubiquitousItemDownloadingStatusKey, .fileSizeKey])
            guard facts.isRegularFile == true, facts.isSymbolicLink == false, facts.volumeIsLocal == true,
                  facts.ubiquitousItemDownloadingStatus != .notDownloaded, let size = facts.fileSize,
                  (1...maxBytes).contains(size) else { throw CocoaError(.fileReadNoPermission) }
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
            let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? input.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == size else {
                throw CocoaError(.fileReadNoPermission)
            }
            var bytes = Data(capacity: size)
            while bytes.count < size {
                try Task.checkCancellation()
                // Drain the temporary Foundation buffer between reads, even on a long-lived worker.
                let count = min(512 * 1024, size - bytes.count)
                guard let block = try autoreleasepool(invoking: { try input.read(upToCount: count) }),
                      !block.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                bytes.append(block)
            }
            return bytes
        }
    }
    #endif

    /// Inspect the same in-memory bytes sent to the decoder. No tag can trigger an artwork fetch.
    func audio() async throws -> (Data, String?) {
        let bytes = try await load()
        try Task.checkCancellation()
        guard (1...Self.maxBytes).contains(bytes.count) else { throw CocoaError(.fileReadCorruptFile) }
        let label: String? = bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var source = buffer
            return withUnsafeMutablePointer(to: &source) { pointer in
                var file: AudioFileID?
                guard AudioFileOpenWithCallbacks(pointer, { context, offset, length, output, count in
                    count.pointee = 0
                    let input = context.assumingMemoryBound(to: UnsafeRawBufferPointer.self).pointee
                    guard offset >= 0, offset <= input.count, let start = input.baseAddress else { return -1 }
                    let size = min(Int(length), input.count - Int(offset))
                    output.copyMemory(from: start.advanced(by: Int(offset)), byteCount: size)
                    count.pointee = UInt32(size)
                    return noErr
                }, nil, { Int64($0.assumingMemoryBound(to: UnsafeRawBufferPointer.self).pointee.count) },
                nil, 0, &file) == noErr, let file else { return nil }
                defer { AudioFileClose(file) }
                var tags: Unmanaged<CFDictionary>?
                var size = UInt32(MemoryLayout.size(ofValue: tags))
                guard AudioFileGetProperty(file, kAudioFilePropertyInfoDictionary, &size, &tags) == noErr,
                      let info = tags?.takeRetainedValue() as? [String: Any] else { return nil }
                let parts = [kAFInfoDictionary_Title, kAFInfoDictionary_Artist].compactMap {
                    (info[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                }.filter { !$0.isEmpty && $0.count <= 160 && $0.rangeOfCharacter(from: .controlCharacters) == nil }
                return parts.isEmpty ? nil : parts.joined(separator: " · ")
            }
        }
        return (bytes, label)
    }
}

@MainActor final class MusicQueue: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var tracks: [MusicTrack] = []
    @Published private(set) var ticket = UUID()
    @Published private(set) var index = 0
    @Published private(set) var position = 0.0
    @Published private(set) var playing = false
    @Published private var pending: Task<Void, Never>?
    @Published var search = ""
    @Published var issue: String?
    @Published private var active = true
    private let allowed: @MainActor () -> Bool
    private let create: (Data) throws -> AVAudioPlayer
    private var player: AVAudioPlayer?
    var duration: Double { player?.duration ?? 0 }
    var loading: Bool { pending != nil }
    var matches: [MusicTrack] {
        tracks.filter { search.isEmpty || $0.label.localizedStandardContains(search) || $0.name.localizedStandardContains(search) }
    }

    init(allowed: @escaping @MainActor () -> Bool, create: @escaping (Data) throws -> AVAudioPlayer = { try AVAudioPlayer(data: $0) }) {
        self.allowed = allowed
        self.create = create
    }

    func accepts(_ ticket: UUID) -> Bool { active && self.ticket == ticket && allowed() }

    func setActive(_ value: Bool) {
        active = value
        if !value { clear() }
    }

    func add(_ items: [MusicTrack], ticket: UUID) {
        guard accepts(ticket) else { return }
        guard items.count <= MusicTrack.maxCount - tracks.count else {
            issue = String(localized: "Choose up to 100 tracks in total.")
            return
        }
        issue = nil
        var ids = Set(tracks.map(\.id))
        tracks.append(contentsOf: items.filter { ids.insert($0.id).inserted })
    }

    private func stop() {
        pending?.cancel()
        pending = nil
        player?.delegate = nil
        player?.stop()
        player = nil
        playing = false
        position = 0
        issue = nil
    }

    func clear() {
        stop()
        ticket = UUID()
        tracks = []
        index = 0
        search = ""
    }

    func remove(_ id: UUID) {
        guard let i = tracks.firstIndex(where: { $0.id == id }) else { return }
        if i == index { stop() }
        tracks.remove(at: i)
        if i < index || index == tracks.count { index = max(0, index - 1) }
        if tracks.isEmpty { clear() }
    }

    func tick() {
        guard active, allowed() else { clear(); return }
        if playing, let player, player.currentTime.isFinite { position = min(duration, max(0, player.currentTime)) }
    }

    func seek(_ seconds: Double) {
        guard active, allowed() else { clear(); return }
        guard let player, seconds.isFinite else { return }
        position = min(duration, max(0, seconds))
        player.currentTime = position
    }

    private func fail() {
        stop()
        issue = String(localized: "Couldn’t play this file. Choose a supported audio file up to 64 MB.")
    }

    func toggle() {
        guard active, allowed() else { clear(); return }
        guard !loading else { stop(); return }
        guard !tracks.isEmpty else { return }
        guard let player else { play(tracks[index].id); return }
        if playing { player.pause(); playing = false }
        else if player.play() { playing = true }
        else { fail() }
    }

    func move(_ step: Int) {
        if tracks.indices.contains(index + step) { play(tracks[index + step].id) }
    }

    func play(_ id: UUID) {
        guard active, allowed() else { clear(); return }
        guard let selected = tracks.firstIndex(where: { $0.id == id }) else { return }
        stop()
        index = selected
        let track = tracks[index]
        pending = Task { [weak self, ticket] in
            let audio = try? await track.audio()
            guard let self, !Task.isCancelled else { return }
            guard self.accepts(ticket) else { self.clear(); return }
            self.pending = nil
            guard let (data, label) = audio, let player = try? self.create(data),
                  player.duration.isFinite, player.duration > 0 else { self.fail(); return }
            self.tracks[self.index].title = label
            self.player = player
            player.delegate = self
            self.toggle()
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard self.player === player, playing else { return }
        guard active, allowed() else { clear(); return }
        guard flag else { fail(); return }
        stop()
        move(1)
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        if self.player === player { fail() }
    }
}
