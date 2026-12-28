// Network shares: address rules, credential scoping, WebDAV and web-folder listings.
// Run: scripts/test-network-shares.sh

import Foundation
import CryptoKit

private var failures = 0
private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() { print("PASS  \(name)") } else { failures += 1; print("FAIL  \(name)") }
}

@main
enum NetworkSharesTests {
    static func listeningFiles() {
        let root = URL(string: "https://library.invalid/users/")!
        let folder = root.appendingPathComponent("Audio", isDirectory: true)
        let share = NetworkShare(id: UUID(), name: "Home", kind: .webdav, url: root.absoluteString,
                                 username: "", addedAt: Date())
        func file(_ path: String, _ name: String? = nil, size: Int64? = 8, directory: Bool = false) -> NetworkShareEntry {
            let url = URL(string: path, relativeTo: folder)!.absoluteURL
            return NetworkShareEntry(name: name ?? url.lastPathComponent, url: url, isFolder: directory, size: size)
        }
        let rows = [file("B%20side.m4a"), file("A.flac", size: nil), file("A.flac"), file("C.MP3", size: 20),
                    file(".hidden.aac"), file("nested/sound.wav"), file("D.aiff", size: 21), file("index.m3u"),
                    file("https://elsewhere.invalid/users/Audio/wrong.mp3"), file("../other.wav"),
                    file("bad%2Fpath.mp3"), file("unknown.txt", "spoof.mp3"), file("song.m4a?token=1"),
                    file("disabled.wav", size: 0), file("folder.mp3", directory: true), file("video.mkv")]
        let directory = NetworkShareDirectory(rows, location: folder)
        func titles(_ listing: NetworkShareDirectory, _ parent: URL = folder, mounted: NetworkShare? = nil) -> [String] {
            listing.musicFiles(in: parent, share: mounted ?? share, maxBytes: 20).map(\.name)
        }
        check("only unique, direct, supported music within the cap", titles(directory) == ["A.flac", "B side.m4a", "C.MP3"])
        check("music never enters video results", directory.visible.filter { !$0.isFolder }.map(\.name) == ["video.mkv"])
        check("another directory cannot replay these tracks", titles(directory, root).isEmpty)
        check("no music actions in an excluded folder", titles(NetworkShareDirectory(rows + [file(".nomedia")], location: folder)).isEmpty)
        check("no listening after a redirected listing", titles(NetworkShareDirectory(rows, direct: false, location: folder)).isEmpty)
        var other = share
        other.kind = .smb
        check("SMB cannot be passed to the HTTPS reader", titles(directory, mounted: other).isEmpty)
        other.kind = .http
        other.url = "http://library.invalid/users/"
        let clear = URL(string: other.url)!
        let songs = NetworkShareDirectory([file(other.url + "file.mp3")], location: clear)
        check("a cleartext share never offers music", titles(songs, clear, mounted: other).isEmpty)
    }

    static func main() {
        addresses()
        smb()
        scoping()
        webDAV()
        propertyStatuses()
        webFolders()
        siblingSubtitles()
        privateFolders()
        listeningFiles()
        seriesFolders()
        do { try savedSeries() } catch { check("cold series correction replay", false) }
        subtitleWiring()
        if failures > 0 { print("\n\(failures) check(s) failed"); exit(1) }
        print("\nAll network share checks passed")
    }

    static func siblingSubtitles() {
        let root = URL(string: "https://nas.invalid/films/")!
        func entry(_ path: String, _ name: String? = nil, size: Int64? = nil) -> NetworkShareEntry {
            let url = URL(string: path, relativeTo: root)!.absoluteURL
            return .init(name: name ?? url.lastPathComponent, url: url, isFolder: false, size: size)
        }
        let movie = entry("Film.S01E01.mp4", "WebDAV title.mkv")
        let files = [
            movie, entry("Film.S01E01.srt"), entry("Film.S01E01.en.forced.ass"), entry("Film.S01E01.pt-BR.vtt"),
            entry("Film.S01E01.FR.SSA"), entry("Film.S01E01.cut.en.srt"), entry("Film.S01E01.cut.srt"),
            entry("Film.S01E01.hdr.srt"), entry("Film.S01E01.new.srt"), entry("Film.S01E01.alt.vtt"), entry("Film.S01E010.srt"),
            entry("Film.S01E02.en.srt", "Film.S01E01.en.srt"), entry("Film.S01E01.srt.zip"),
            entry("Film.S01E01.es.srt", size: Int64(NetworkSharePolicy.maxSubtitleBytes + 1)),
            entry("Film.S01E01.it.srt", size: 0), entry("Film.S01E01.srt?session=x"),
            entry("Film.S01E01.srt#tag"), entry("Film.S01E01%2F.srt"), entry("other/Film.S01E01.srt"),
            entry("https://other.invalid/films/Film.S01E01.srt"), entry("https://bad@nas.invalid/films/Film.S01E01.srt")
        ]
        let videos = NetworkSharePolicy.visible(files)
        check("sidecars use exact file paths, never display names, and stay out of the grid",
              videos.count == 1 && Set(videos[0].subtitles.map { $0.url.lastPathComponent }) ==
                ["Film.S01E01.srt", "Film.S01E01.en.forced.ass", "Film.S01E01.pt-BR.vtt", "Film.S01E01.FR.SSA"])
        check("labels never contain a path or a video name", videos.first?.subtitles.allSatisfy { !$0.label.contains("Film") } == true)
        let scripted = [
            movie, entry("Film.S01E01.zh-Hans.srt"), entry("Film.S01E01.zh-Hant-TW.sdh.vtt"),
            entry("Film.S01E01.forced.sr-Latn.ass"), entry("Film.S01E01.es-419.ssa"),
            entry("Film.S01E01.en-cut.srt"), entry("Film.S01E01.en-Fake.srt"),
            entry("Film.S01E01.zh-Hant-TW-GB.vtt"), entry("Film.S01E01.sr-Latn.note.srt")
        ]
        let scriptChoices = NetworkSharePolicy.visible(scripted).first?.subtitles ?? []
        check("sibling labels preserve recognized language scripts and regions in every supported format",
              Set(scriptChoices.map(\.label)) == ["ZH-HANS · SRT", "ZH-HANT-TW · SDH · VTT",
                                                 "FORCED · SR-LATN · ASS", "ES-419 · SSA"])
        func preferred(_ choices: [NetworkShareSubtitle], _ language: String, rejected: [String] = []) -> String? {
            NetworkSharePolicy.preferredSubtitle(choices, language: language, rejected: rejected) {
                String($0.split(separator: "-").first ?? "")
            }?.label
        }
        check("the explicit language shortcut keeps scripts and regions and respects rejected roles",
              preferred(scriptChoices, "zh-Hant-TW") == "ZH-HANT-TW · SDH · VTT" &&
              preferred(scriptChoices, "zh-Hant-TW", rejected: ["SDH"]) == nil &&
              preferred(scriptChoices, "zh-Hans") == "ZH-HANS · SRT" &&
              preferred(scriptChoices, "zh-Hant-HK") == nil && preferred(scriptChoices, "es-419") == "ES-419 · SSA")
        check("ambiguous, forced-only and unlabelled siblings require a deliberate row choice",
              preferred(scriptChoices, "zh") == nil && preferred(scriptChoices, "sr-Latn") == nil &&
              preferred(videos.first?.subtitles ?? [], "en") == nil)
        check("a hearing preference cannot resolve different unrequested scripts",
              NetworkSharePolicy.preferredSubtitle(scriptChoices, language: "zh", rejected: [], preferHearing: true) {
                  String($0.split(separator: "-").first ?? "")
              } == nil)
        let conflicting = NetworkSharePolicy.visible([movie, entry("Film.S01E01.pt-BR.mkv"), entry("Film.S01E01.pt-BR.srt")])
        check("a tagged second edition stays ambiguous", conflicting.allSatisfy { $0.subtitles.isEmpty })
        for path in ["https://nas.invalid:444/films/Film.S01E01.srt", "http://nas.invalid/films/Film.S01E01.srt",
                     "https://nas.invalid/films%2FFilm.S01E01.srt", "/films/%252e%252e/Film.S01E01.srt",
                     "/films/%5c/Film.S01E01.srt", "https://nas.invalid/films/Film.S01E01.srt?x=1"] {
            check("subtitle destination must be one direct sibling",
                  !NetworkSharePolicy.permitsSubtitle(entry(path).url, beside: movie.url, root: root))
        }
        check("two editions with a shared stem are ambiguous", NetworkSharePolicy.visible(
            [movie, entry("Film.S01E01.mkv"), entry("Film.S01E01.en.srt")]).allSatisfy { $0.subtitles.isEmpty })
        let capped = ["en", "de", "fr", "cs", "es", "hu", "ja", "it", "pl", "zh", "hi", "bn", "nl", "eng", "por", "ko", "ru"]
            .map { entry("Film.S01E01.\($0).srt") }
        check("only a bounded number of siblings is offered", NetworkSharePolicy.visible([movie] + capped)
            .first?.subtitles.count == 16)
        check("the same sidecar cannot ambiguously match a second video", NetworkSharePolicy.visible(
            [movie, entry("Film.S01E01.en.mkv"), entry("Film.S01E01.en.srt")]).allSatisfy { $0.subtitles.isEmpty })
        let smb = URL(string: "smb://nas/Films/")!
        let smbRows = NetworkSharePolicy.smbEntries([("A B.mkv", 8), ("A B.de.srt", 8), ("A B.fr.srt", 7)], directory: smb)
        check("SMB captions come from sibling regular files", NetworkSharePolicy.visible(smbRows)
            .first(where: { $0.isVideo })?.subtitles.map(\.url) == [smb.appendingPathComponent("A B.de.srt")])
    }

    static func seriesFolders() {
        let root = URL(string: "https://nas.invalid/videos/")!
        let series = root.appendingPathComponent("Bird", isDirectory: true)
        let mount = UUID()
        var matches = NetworkShareMatching<String>()
        func open(_ url: URL) -> NetworkShareScan {
            let scan = matches.begin(share: mount, root: root, directory: url, viewer: "a")!
            matches.finish(scan, viewer: "a", allowed: true)
            matches.set(.enabled, for: scan, viewer: "a")
            return scan
        }
        func episode(_ folder: URL, _ file: String, _ scan: NetworkShareScan) -> NetworkShareEpisode? {
            let row = NetworkShareEntry(name: "Display name.mkv", url: folder.appendingPathComponent(file), isFolder: false, size: nil)
            return NetworkShareDirectory([row]).rows(matching: scan).first?.episode
        }
        _ = open(root)
        _ = open(series)
        let a = series.appendingPathComponent("Season 01", isDirectory: true)
        let b = series.appendingPathComponent("S02", isDirectory: true)
        let first = open(a), second = open(b)
        let one = episode(a, "Bird.S01E08.mp4", first)!
        let two = episode(b, "Bird.S02E03.mkv", second)!
        let different = episode(b, "Bird.S01E03.mkv", second)!
        let sibling = episode(b, "Birds.S02E03.mkv", second)!
        matches.rename(one, to: "Corrected", in: first, viewer: "a")
        check("one correction reaches the checked sibling season", matches.name(two, in: second, viewer: "a") == "Corrected")
        check("season number and exact parent both matter", matches.name(different, in: second, viewer: "a") == nil &&
              matches.name(sibling, in: second, viewer: "a") == nil)
        check("a sibling response cannot mint an episode for this scan", episode(b, "Bird.S02E03.mkv", first) == nil)
        matches.rename(two, to: "Newer", in: second, viewer: "a")
        matches.undo(one, in: first, viewer: "a")
        check("undo crosses seasons without joining unrelated directories", matches.name(two, in: second, viewer: "a") == "Corrected")
        let mixedSeasons = ["Bird.S01E08.mp4", "Bird.S02E03.mkv"].map {
            NetworkShareEntry(name: $0, url: a.appendingPathComponent($0), isFolder: false, size: nil)
        }
        let preview = NetworkShareDirectory(mixedSeasons).rows(matching: first)
        check("a misplaced season cannot inflate the count of episodes covered by a correction",
              preview.compactMap { $0.episode?.count } == [1, 1])
        let encodes = ["Bird.S01E01.mp4", "Bird.S01E01.mkv"].map {
            NetworkShareEntry(name: $0, url: a.appendingPathComponent($0), isFolder: false, size: nil)
        }
        let ambiguous = NetworkShareDirectory(encodes).rows(matching: first)
        check("two encodes of the same episode remain browsable but cannot claim a correction",
              ambiguous.count == 2 && ambiguous.allSatisfy { $0.episode == nil })
        matches.set(.off, for: first, viewer: "a")
        matches.set(.enabled, for: first, viewer: "a")
        check("stopping matching actually clears the shared correction", matches.name(one, in: first, viewer: "a") == nil)

        let standalone = UUID()
        func fromRoot(_ url: URL) -> NetworkShareScan {
            let scan = matches.begin(share: standalone, root: series, directory: url, viewer: "a")!
            matches.finish(scan, viewer: "a", allowed: true)
            matches.set(.enabled, for: scan, viewer: "a")
            return scan
        }
        _ = fromRoot(series)
        let seasonOne = fromRoot(a), seasonTwo = fromRoot(b)
        let bird = episode(a, "Bird.S01E08.mp4", seasonOne)!
        let next = episode(b, "Bird.S02E03.mkv", seasonTwo)!
        matches.rename(bird, to: "Root series", in: seasonOne, viewer: "a")
        check("a mount rooted at the series can correct its child seasons",
              matches.name(next, in: seasonTwo, viewer: "a") == "Root series")
    }

    static func savedSeries() throws {
        let root = URL(string: "https://nas.invalid/videos/")!
        let series = root.appendingPathComponent("Bird", isDirectory: true)
        let first = series.appendingPathComponent("Season 1", isDirectory: true)
        let second = series.appendingPathComponent("Season 2", isDirectory: true)
        let privateTree = root.appendingPathComponent("Private", isDirectory: true)
        let mount = NetworkShare(id: UUID(), name: "My videos", kind: .webdav, url: root.absoluteString,
                                 username: "local-person", addedAt: Date())
        let profile = UUID()
        let scope = NetworkShareMatchScope(share: mount, account: "account-owner", profile: profile)!
        let key = SymmetricKey(size: .bits256)
        var matches = NetworkShareMatching<String>()
        var viewer = "epoch A"
        func open(_ url: URL, allowed: Bool = true) -> NetworkShareScan {
            let scan = matches.begin(share: mount.id, root: root, directory: url, viewer: viewer)!
            matches.finish(scan, viewer: viewer, allowed: allowed)
            return scan
        }
        func sample(_ url: URL, _ name: String, _ scan: NetworkShareScan) -> NetworkShareEpisode {
            let entry = NetworkShareEntry(name: name, url: url.appendingPathComponent(name), isFolder: false, size: nil)
            return NetworkShareDirectory([entry]).rows(matching: scan)[0].episode!
        }
        func cold(_ bytes: Data, epoch: String) throws -> NetworkShareScan {
            matches = .init()
            viewer = epoch
            let scan = matches.begin(share: mount.id, root: root, directory: root, viewer: viewer)!
            try matches.restore(bytes, scope: scope, scan: scan, viewer: viewer, key: key)
            return scan
        }
        _ = open(root)
        _ = open(series)
        let firstScan = open(first)
        let secondScan = open(second)
        matches.set(.enabled, for: firstScan, viewer: viewer)
        matches.set(.enabled, for: secondScan, viewer: viewer)
        let excluded = open(privateTree)
        matches.set(.excluded, for: excluded, viewer: viewer)
        let old = sample(first, "Bird.S01E08.mp4", firstScan)
        matches.rename(old, to: "Correct name", in: firstScan, viewer: viewer)
        matches.rename(old, to: "Current name", in: firstScan, viewer: viewer)
        let bytes = try matches.archive(scope: scope, viewer: viewer, key: key)
        check("the stored envelope reveals no path, title or mount identity",
              ["Current name", "Correct name", "Bird", "nas.invalid", "local-person", "account-owner",
               profile.uuidString, mount.id.uuidString].allSatisfy { bytes.range(of: Data($0.utf8)) == nil })
        let start = try cold(bytes, epoch: "epoch B")
        let early = open(second)
        check("the envelope never authorises an unseen ancestor", matches.mode(early, viewer: viewer) == .blocked)
        matches.finish(start, viewer: viewer, allowed: true)
        let excludedAgain = open(privateTree)
        check("folder exclusions survive a restart", matches.mode(excludedAgain, viewer: viewer) == .excluded)
        _ = open(series)
        let secondAgain = open(second)
        let later = sample(second, "Bird.S02E03.mkv", secondAgain)
        check("freshly scanned sibling season sees the durable series edit",
              matches.name(later, in: secondAgain, viewer: viewer) == "Current name")
        matches.undo(old, in: firstScan, viewer: "epoch A")
        matches.rename(old, to: "Wrong epoch", in: secondAgain, viewer: viewer)
        check("neither a previous owner epoch nor its old episode can write",
              matches.name(later, in: secondAgain, viewer: viewer) == "Current name")
        matches.undo(later, in: secondAgain, viewer: viewer)
        let undone = try matches.archive(scope: scope, viewer: viewer, key: key)
        let reopened = try cold(undone, epoch: "epoch C")
        matches.finish(reopened, viewer: viewer, allowed: true)
        _ = open(series)
        let firstAgain = open(first)
        let current = sample(first, "Bird.S01E08.mp4", firstAgain)
        check("undo from season two still applies to season one after a second restart",
              matches.name(current, in: firstAgain, viewer: viewer) == "Correct name")
        let replacement = NetworkShare(id: UUID(), name: mount.name, kind: mount.kind, url: mount.url,
                                       username: mount.username, addedAt: Date())
        var moved = mount
        moved.url = "https://nas.invalid/different/"
        var relogged = mount
        relogged.username = "other-user"
        var damaged = bytes
        damaged[damaged.startIndex] ^= 1
        let attempts = [
            (bytes, NetworkShareMatchScope(share: mount, account: "other-owner", profile: profile)!, viewer, key),
            (bytes, NetworkShareMatchScope(share: mount, account: "account-owner", profile: UUID())!, viewer, key),
            (bytes, NetworkShareMatchScope(share: replacement, account: "account-owner", profile: profile)!, viewer, key),
            (bytes, NetworkShareMatchScope(share: moved, account: "account-owner", profile: profile)!, viewer, key),
            (bytes, NetworkShareMatchScope(share: relogged, account: "account-owner", profile: profile)!, viewer, key),
            (damaged, scope, viewer, key),
            (bytes, scope, "epoch B", key),
            (bytes, scope, viewer, SymmetricKey(size: .bits256))
        ]
        for (data, identity, owner, secret) in attempts {
            var fresh = NetworkShareMatching<String>()
            let scan = fresh.begin(share: mount.id, root: root, directory: root, viewer: viewer)!
            do {
                try fresh.restore(data, scope: identity, scan: scan, viewer: owner, key: secret)
                check("mismatched owner, mount, credentials, epoch or damaged data rejected", false)
            } catch {
                fresh.finish(scan, viewer: viewer, allowed: true)
                let other = fresh.begin(share: mount.id, root: root, directory: privateTree, viewer: viewer)!
                fresh.finish(other, viewer: viewer, allowed: true)
                check("failed restore never partially applies a saved rule", fresh.mode(other, viewer: viewer) == .off)
            }
        }
        _ = open(series, allowed: false)
        let scrubbed = try matches.archive(scope: scope, viewer: viewer, key: key)
        let checked = try cold(scrubbed, epoch: "epoch D")
        matches.finish(checked, viewer: viewer, allowed: true)
        _ = open(series)
        let clean = open(first)
        check("a marker removes saved opt-ins below it even after restart", matches.mode(clean, viewer: viewer) == .off)
        matches.set(.enabled, for: clean, viewer: viewer)
        let unedited = sample(first, "Bird.S01E08.mp4", clean)
        check("a marker clears saved corrections too", matches.name(unedited, in: clean, viewer: viewer) == nil)
    }

    static func privateFolders() {
        let root = URL(string: "https://nas.invalid/videos/")!
        let selected = root.appendingPathComponent("Drama", isDirectory: true)
        let mount = UUID()
        func entry(_ file: String) -> NetworkShareEntry {
            .init(name: file, url: selected.appendingPathComponent(file), isFolder: false, size: nil)
        }
        let raw = [entry("Bird.S01E01.mp4"), entry("Bird.S02E10.mkv"), entry("Bird.S02E10.en.srt"),
                   entry("Birds.S01E01.mp4"), entry("Bird.S01E01-E02.mkv"), entry("Bird.S01E01.S01E02.mov")]
        var matches = NetworkShareMatching<String>()
        func open(_ url: URL, id: UUID = mount, viewer: String = "a", allowed: Bool = true) -> NetworkShareScan {
            let scan = matches.begin(share: id, root: root, directory: url, viewer: viewer)!
            matches.finish(scan, viewer: viewer, allowed: allowed)
            return scan
        }
        let parent = open(root)
        let folder = open(selected)
        let listing = NetworkShareDirectory(raw)
        check("browsing never opts into matching", matches.mode(folder, viewer: "a") == .off &&
              listing.rows(matching: nil).allSatisfy { $0.episode == nil && $0.subtitles.isEmpty })
        matches.set(.enabled, for: folder, viewer: "a")
        let rows = listing.rows(matching: folder)
        guard let first = rows.first(where: { $0.name == "Bird.S01E01.mp4" })?.episode,
              let later = rows.first(where: { $0.name == "Bird.S02E10.mkv" })?.episode else {
            check("plain SxxEyy files are recognised", false)
            return
        }
        check("only exact unambiguous episodes share a preview", first.series == later.series &&
              first.count == 2 && later.count == 2 && rows.compactMap(\.episode).count == 3)
        check("opted-in folders retain exact subtitle choices", rows.flatMap(\.subtitles).count == 1)
        matches.rename(first, to: "New series", in: folder, viewer: "a")
        check("one correction covers these two seasons only", matches.name(later, in: folder, viewer: "a") == "New series")
        let otherID = UUID()
        _ = open(root, id: otherID)
        let other = open(selected, id: otherID)
        matches.set(.enabled, for: other, viewer: "a")
        check("same folder and series on another mount stay separate", matches.name(later, in: other, viewer: "a") == nil)
        let sibling = open(root.appendingPathComponent("Drama2", isDirectory: true))
        matches.set(.enabled, for: sibling, viewer: "a")
        check("same mount and series in a sibling folder stay separate", matches.name(first, in: sibling, viewer: "a") == nil)
        matches.rename(first, to: "Second edit", in: folder, viewer: "a")
        matches.undo(later, in: folder, viewer: "a")
        check("undo from another episode restores the previous name", matches.name(later, in: folder, viewer: "a") == "New series")
        matches.rename(first, to: "/home/family", in: folder, viewer: "a")
        check("raw paths and other viewers are refused", matches.name(first, in: folder, viewer: "a") == "New series" &&
              matches.name(first, in: folder, viewer: "b") == nil)
        matches.set(.excluded, for: parent, viewer: "a")
        check("a parent exclusion retires existing labels", matches.name(first, in: folder, viewer: "a") == nil)
        let child = open(selected)
        matches.set(.enabled, for: child, viewer: "a")
        check("a child cannot override an excluded parent", matches.mode(child, viewer: "a") == .blocked)
        matches.set(.off, for: parent, viewer: "a")
        let protected = open(root, allowed: false)
        let hidden = open(selected)
        check("a parent marker cannot be overridden", matches.mode(protected, viewer: "a") == .blocked &&
              matches.mode(hidden, viewer: "a") == .blocked)
        _ = open(root)
        let refreshed = open(selected)
        matches.set(.enabled, for: refreshed, viewer: "a")
        let failed = matches.begin(share: mount, root: root, directory: root, viewer: "a")!
        check("an unfinished or failed refresh retires descendants", matches.mode(refreshed, viewer: "a") == .blocked)
        _ = open(root, allowed: false)
        matches.finish(failed, viewer: "a", allowed: true)
        let stale = open(selected)
        check("a late clean response cannot reopen a private tree", matches.mode(stale, viewer: "a") == .blocked)
        _ = open(root, viewer: "b")
        check("viewer replacement clears previous choices", matches.mode(other, viewer: "a") == .blocked)
        let marker = NetworkShareEntry(name: "Visible.mkv", url: entry(".nomedia").url, isFolder: false, size: nil)
        let html = NetworkSharePolicy.parseHTMLIndex(#"<a href="%2Enomedia">hidden</a>"#, directory: selected, root: root)
        for records in [[marker], html, [entry(".NOMEDIA")]] {
            let marked = NetworkShareDirectory(raw + records)
            let visible = marked.rows(matching: folder)
            check("markers precede visibility and subtitle association", !marked.allowsMatching &&
                  visible.count == 5 && visible.allSatisfy { $0.subtitles.isEmpty && $0.episode == nil })
        }
        check("unverified listings cannot be matched", !NetworkShareDirectory(raw, direct: false).allowsMatching)
        let markers = ["<a href=.nomedia>", "/a/%2Enomedia<", "<a href=&#46;NOMEDIA>",
                       "<a href=.%6Eomedia>", "<a href=%2E%6Eomedia>", #"<a href="&period;nomedia">"#,
                       #"<a href="&amp;#46;n&#111;media">"#, #"<a href="%2E%6eomedia">"#,
                       "<D:href><![CDATA[/root/.nomedia]]></D:href>"]
        check("unquoted and encoded raw markers count before parsing",
              markers.allSatisfy { NetworkSharePolicy.hasRawMarker(Data($0.utf8)) })
        let composed = URL(string: "https://nas.invalid/videos/caf%C3%A9/")!
        let foreign = "/videos/cafe%CC%81/"
        let own = "/videos/caf%C3%A9/"
        for path in [foreign, own] {
            let links = ["Bird.S01E01.mp4", "Bird.S01E01.en.srt"].map { path + $0 }
            let anchors = links.map { "<a href=\"\($0)\">File</a>" }.joined()
            let xml = "<multistatus>" + links.map { "<response><href>\($0)</href></response>" }.joined() + "</multistatus>"
            let htmlRows = NetworkSharePolicy.parseHTMLIndex(anchors, directory: composed, root: root)
            let davRows = NetworkSharePolicy.parseWebDAV(Data(xml.utf8), directory: composed, root: root)
            let exact = path.utf8.elementsEqual(own.utf8)
            check("only the byte-identical parent may supply children", htmlRows.count == (exact ? 2 : 0)
                  && davRows?.count == htmlRows.count && NetworkSharePolicy.visible(htmlRows).flatMap(\.subtitles).count == (exact ? 1 : 0))
        }
        check("unicode equivalence cannot authorise a different share root",
              !NetworkSharePolicy.isInside(URL(string: "https://nas.invalid" + foreign + "Film.mkv")!, root: composed))
        check("a video name containing the marker is not a marker",
              !NetworkSharePolicy.hasRawMarker(Data("href=\"home.nomedia.mp4\"".utf8)))
        let erased = NetworkShareDirectory(rows + [marker]).rows(matching: folder)
        check("a marked listing strips previously associated captions and labels",
              erased.allSatisfy { $0.subtitles.isEmpty && $0.episode == nil && $0.matching == nil })
        let missing = open(selected, viewer: "b")
        let isolated = open(selected, id: UUID(), viewer: "b")
        check("a missing parent is never inferred", matches.mode(isolated, viewer: "b") == .blocked)
        check("a new viewer starts without another viewer's opt-in", matches.mode(missing, viewer: "b") == .off)
        matches.set(.enabled, for: missing, viewer: "b")
        matches.remove(share: mount)
        check("removal invalidates the mount", matches.mode(missing, viewer: "b") == .blocked)
    }

    static func subtitleWiring() {
        // The standalone fixture cannot start SwiftUI. Keep it tied to each production launch route.
        func source(_ path: String) -> String {
            (try? String(contentsOfFile: "app/" + path + ".swift", encoding: .utf8)) ?? ""
        }
        for (screen, launch, value, host) in [
            ("SourcesiOS/iOSNetworkSharesView", "SourcesiOS/iOSRootView", "item", "Sources/PlayerScreen"),
            ("SourcesTV/TVNetworkSharesView", "SourcesTV/RootTabView", "req", "SourcesTV/TVPlayerView")
        ] {
            check("the selected share reaches \(host)", source(screen).contains("playbackTarget(share, for: entry, viewer: viewer)")
                && source(screen).contains("shareCaptions: target.captions")
                && source(launch).contains("shareCaptions: \(value).shareCaptions"))
            check("the browser exposes folder controls and edits without exporting its corrected title",
                  source(screen).contains("NetworkShareMatchingControls(listing: $folderListing)") &&
                  source(screen).contains("NetworkShareSeriesEditor(entry: entry, viewer: viewer)") &&
                  source(screen).contains("url: target.url, title: entry.name, headers: target.headers"))
            let player = source(host)
            check("only the current player offers a local share caption in \(host)",
                  player.contains("selectShareCaption(choice)") && player.contains("shareCaptions.permits(curURL ?? url")
                  && player.contains("NetworkShareCaptionSelection(captions: shareCaptions")
                  && player.contains("mountTimedLocalSubtitle(source, subtitleKey: key")
                  && player.contains("sourcePermit: source.permitsUse, completion: mounted"))
            let shortcut = player.components(separatedBy: "func togglePreferredSubtitle()").last?
                .components(separatedBy: "func autoSelectAddonSubtitleIfNeeded()").first ?? ""
            check("the preferred captions shortcut keeps the verified sibling language on \(host)",
                  shortcut.contains("NetworkShareCaptionSelection.preferred(availableShareCaptions") &&
                  shortcut.contains("selectShareCaption(sibling)") &&
                  player.contains("title: title, lang: choice.language ??") &&
                  shortcut.contains("MoatConsent.contributeAndConsume && VortXSyncManager.shared.isSignedIn") &&
                  shortcut.contains("sibling: sibling?.language") &&
                  player.contains("NetworkShareCaptionSelection.preferred(offers.folder, preferences: playbackTrackPreferences)"))
        }
        let mpv = source("Sources/Player/MPVMetalViewController")
        let prepared = mpv.components(separatedBy: "func mountPreparedLocalSubtitle(").last?
            .components(separatedBy: "func reselectMountedSubtitle(").first ?? ""
        let queue = prepared.components(separatedBy: "queue.async").last ?? ""
        check("a queued MPV mount rechecks the original grant before sub-add",
              queue.contains("guard sourcePermit?() != false, self.mountLocalExternalSubtitle(")
              && queue.contains("releaseUninstalledAutomaticSubtitleFile(bytes: bytes)"))
        check("only the live grant and exact engine generation can register its track",
              queue.contains("self.externalSubtitleRequestGeneration == mountGeneration, sourcePermit?() != false")
              && queue.contains("return mountGeneration"))
        let store = source("SourcesShared/NetworkShareStore")
        check("caption credentials require an authoritative read", store.contains("Keychain.confirmedString("))
        check("the share browser loads, saves and retires its own sealed series choices",
              store.contains("matching.restore(") && store.contains("staged.archive(") &&
              store.contains("NetworkShareMatchFiles.remove(share.id)") &&
              store.contains("binding.credential.namespace") && store.contains("binding.profileID") &&
              store.contains("guard store.change(") && !store.contains("or restart the app"))
        let selection = source("Sources/Player/NetworkShareCaptionSelection")
        check("share bytes are converted locally without automatic timing", selection.contains("ViewerSubtitleFile.load(bytes,")
              && selection.contains("kind: .file") && selection.contains("eligible: false, mount: apply")
              && selection.contains("captions.isActive && access.isCurrent()"))
    }

    static func addresses() {
        check("a bare host gets http and a trailing slash",
              NetworkSharePolicy.rootURL("nas.local:5005/video")?.absoluteString == "http://nas.local:5005/video/")
        check("https and an existing slash are kept",
              NetworkSharePolicy.rootURL(" https://NAS.local/dav/ ")?.absoluteString == "https://NAS.local/dav/")
        check("a host alone becomes its root folder", NetworkSharePolicy.rootURL("192.168.1.20")?.absoluteString == "http://192.168.1.20/")
        check("a login in the address is refused", NetworkSharePolicy.rootURL("http://me:secret@nas.local/") == nil)
        check("other schemes are refused", NetworkSharePolicy.rootURL("smb://nas.local/video") == nil
              && NetworkSharePolicy.rootURL("ftp://nas.local/") == nil && NetworkSharePolicy.rootURL("file:///etc/") == nil)
        check("queries and empty input are refused", NetworkSharePolicy.rootURL("http://nas.local/?a=1") == nil
              && NetworkSharePolicy.rootURL("   ") == nil)
    }

    static func smb() {
        check("smb addresses keep their share and gain a slash",
              NetworkSharePolicy.smbRootURL(" smb://NAS.local/Movies ")?.absoluteString == "smb://NAS.local/Movies/")
        check("Windows paths become smb addresses",
              NetworkSharePolicy.smbRootURL(#"\\192.168.1.20\Movies\Kids"#)?.absoluteString == "smb://192.168.1.20/Movies/Kids/")
        check("spaces are escaped", NetworkSharePolicy.smbRootURL("smb://nas/My Videos")?.absoluteString == "smb://nas/My%20Videos/")
        check("a bare server is a root that lists its shares", NetworkSharePolicy.smbRootURL("smb://nas")?.absoluteString == "smb://nas/")
        check("logins in the address and non-smb text are refused",
              NetworkSharePolicy.smbRootURL("smb://me:pw@nas/Movies") == nil && NetworkSharePolicy.smbRootURL("http://nas/") == nil
                  && NetworkSharePolicy.smbRootURL("nas/Movies") == nil)

        let server = URL(string: "smb://nas/")!
        let shares = NetworkSharePolicy.smbEntries([("Movies", 3), ("IPC$", 6), ("ADMIN$", 3), ("Printer", 4), ("WORKGROUP", 1), (".", 7)],
                                                   directory: server)
        check("a server root lists its shares as folders, without admin or printer shares",
              shares.map(\.name) == ["Movies"] && shares[0].isFolder && shares[0].url.absoluteString == "smb://nas/Movies/")
        let folder = URL(string: "smb://nas/Movies/")!
        let inside = NetworkSharePolicy.visible(NetworkSharePolicy.smbEntries(
            [(".", 7), ("..", 7), ("Season 1", 7), ("Arrival (2016).mkv", 8), ("notes.txt", 8), ("Stray share", 3), ("a/b.mkv", 8)],
            directory: folder))
        check("inside a share: folders and videos, dots and odd names dropped",
              inside.map(\.name) == ["Season 1", "Arrival (2016).mkv"]
                  && inside[1].url.absoluteString == "smb://nas/Movies/Arrival%20(2016).mkv"
                  && inside[0].url.absoluteString == "smb://nas/Movies/Season%201/")
        let file = URL(string: "smb://nas/Movies/Arrival%20(2016).mkv")!
        check("the player gets the login inside the address, escaped",
              NetworkSharePolicy.smbPlaybackURL(file, root: folder, username: "me@home", password: "p:w/d")?.absoluteString
                  == "smb://me%40home:p%3Aw%2Fd@nas/Movies/Arrival%20(2016).mkv")
        check("no login, no credentials", NetworkSharePolicy.smbPlaybackURL(file, root: folder, username: "", password: "")?.absoluteString
              == "smb://nas/Movies/Arrival%20(2016).mkv")
        check("never for a file outside the share",
              NetworkSharePolicy.smbPlaybackURL(URL(string: "smb://other/Movies/x.mkv")!, root: folder, username: "me", password: "pw") == nil
                  && NetworkSharePolicy.smbPlaybackURL(URL(string: "smb://nas/Private/x.mkv")!, root: folder, username: "me", password: "pw") == nil)
    }

    static func scoping() {
        let root = URL(string: "https://nas.local:5006/video/")!
        check("the login goes to files inside the share",
              NetworkSharePolicy.headers(for: URL(string: "https://nas.local:5006/video/Films/a.mkv")!, root: root,
                                         username: "me", password: "pw") == ["Authorization": "Basic bWU6cHc="])
        check("never to another host, port, scheme or folder",
              NetworkSharePolicy.headers(for: URL(string: "https://evil.example/video/a.mkv")!, root: root, username: "me", password: "pw").isEmpty
                  && NetworkSharePolicy.headers(for: URL(string: "https://nas.local:5001/video/a.mkv")!, root: root, username: "me", password: "pw").isEmpty
                  && NetworkSharePolicy.headers(for: URL(string: "http://nas.local:5006/video/a.mkv")!, root: root, username: "me", password: "pw").isEmpty
                  && NetworkSharePolicy.headers(for: URL(string: "https://nas.local:5006/videos/a.mkv")!, root: root, username: "me", password: "pw").isEmpty)
        check("not past the root with ..", !NetworkSharePolicy.isInside(URL(string: "https://nas.local:5006/video/../photos/x.jpg")!, root: root))
        check("a share without a login sends nothing",
              NetworkSharePolicy.headers(for: URL(string: "https://nas.local:5006/video/a.mkv")!, root: root, username: "", password: "").isEmpty)
        check("default ports match their schemes",
              NetworkSharePolicy.isInside(URL(string: "http://nas.local:80/v/a.mkv")!, root: URL(string: "http://nas.local/v/")!))
    }

    static func propertyStatuses() {
        let root = URL(string: "https://nas.invalid/films/")!
        func parse(_ body: String) -> [NetworkShareEntry]? {
            NetworkSharePolicy.parseWebDAV(Data(body.utf8), directory: root, root: root)
        }
        let rows = parse("""
        <multistatus xmlns="DAV:" xmlns:v="urn:vendor">
          <response><href>/films/denied.mp4</href><status>HTTP/1.1 403 Forbidden</status>
            <propstat><prop><displayname>Hidden.mp4</displayname></prop><status>HTTP/1.1 200 OK</status></propstat></response>
          <response><href>/films/missing.mkv</href>
            <propstat><prop><getcontentlength>99</getcontentlength></prop><status>HTTP/1.1 404 Not Found</status></propstat></response>
          <response><href>/films/mixed.mp4</href>
            <propstat><prop><getcontentlength>11</getcontentlength><resourcetype><collection/></resourcetype></prop>
              <status>HTTP/1.1 403 Forbidden</status></propstat>
            <propstat><status>HTTP/2 200 OK</status><prop><displayname>Movie &amp; Co.mp4</displayname></prop></propstat>
            <propstat><prop><getcontentlength>8123456789</getcontentlength></prop><status>HTTP/1.1 206 Partial Content</status></propstat>
            <propstat><prop><displayname>Wrong.mp4</displayname><getcontentlength>9</getcontentlength></prop>
              <status>HTTP/1.1 404 Not Found</status></propstat></response>
          <response><v:href>/films/other.mp4</v:href><href>/films/keep.mkv</href>
            <propstat><prop><v:displayname>Other</v:displayname><v:getcontentlength>100</v:getcontentlength>
              <resourcetype><v:collection/></resourcetype><v:extension><collection/><getcontentlength>2</getcontentlength></v:extension>
              <collection/></prop><status>HTTP/1.1 200 OK</status></propstat></response>
          <response><href>/films/Shows</href><propstat><prop><resourcetype><collection/></resourcetype></prop>
            <status>HTTP/1.1 200 OK</status></propstat></response>
          <response><href>/films/invalid.mp4</href><propstat><prop><displayname>Invalid</displayname></prop>
            <status>HTTP/1.1 2000 Invalid</status></propstat></response>
          <response><href>/films/ambiguous.mp4</href><propstat><prop><displayname>Ambiguous</displayname></prop>
            <status>HTTP/1.1 404 Missing</status><status>HTTP/1.1 200 OK</status></propstat></response>
          <response><href>/films/legacy.mp4</href><propstat><prop><getcontentlength>73</getcontentlength></prop></propstat></response>
          <v:response><href>/films/vendor.mp4</href></v:response>
          <v:extension><response><href>/films/nested.mp4</href></response></v:extension>
        </multistatus>
        """) ?? []
        check("WebDAV rejects failed responses, failed-only properties, malformed statuses and foreign rows",
              rows.map(\.name) == ["Movie & Co.mp4", "keep.mkv", "Shows", "legacy.mp4"])
        check("successful property blocks merge without inheriting failed folder or length values",
              rows.first?.size == 8_123_456_789 && rows.first?.isFolder == false)
        check("only a direct DAV resource type can declare a folder",
              rows.map(\.isFolder) == [false, false, true, false] &&
              rows.first(where: { $0.name == "Shows" })?.url.absoluteString == "https://nas.invalid/films/Shows/")
        check("vendor properties cannot supply a name, length or replacement address",
              rows.contains { $0.url.lastPathComponent == "keep.mkv" && $0.name == "keep.mkv" && $0.size == nil })
        check("statusless legacy folders and bare href listings remain readable",
              rows.last?.size == 73 && parse(#"<multistatus><response><href>/films/simple.mp4</href></response></multistatus>"#)?.map(\.name) == ["simple.mp4"])
        let folder = #"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/films/Old/</d:href><d:collection/></d:response></d:multistatus>"#
        check("a legacy Nextcloud folder still opens without propstat", parse(folder)?.first?.isFolder == true)
        check("a vendor multistatus is not a DAV root", parse(#"<multistatus xmlns="urn:vendor"><response><href>/films/other.mp4</href></response></multistatus>"#) == nil)
    }

    static func webDAV() {
        let root = URL(string: "https://nas.local:5006/video/")!
        let directory = URL(string: "https://nas.local:5006/video/Films/")!
        let body = """
        <?xml version="1.0" encoding="UTF-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response><D:href>/video/Films/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat></D:response>
          <D:response><D:href>/video/Films/Dune%20Part%20Two%20(2024)/</D:href><D:propstat><D:prop><D:displayname>Dune Part Two (2024)</D:displayname><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat></D:response>
          <D:response><D:href>https://nas.local:5006/video/Films/Arrival.2016.1080p.mkv</D:href><D:propstat><D:prop><D:getcontentlength>8123456789</D:getcontentlength><D:resourcetype/></D:prop></D:propstat></D:response>
          <D:response><D:href>/video/Films/poster.jpg</D:href><D:propstat><D:prop><D:getcontentlength>2048</D:getcontentlength><D:resourcetype/></D:prop></D:propstat></D:response>
          <D:response><D:href>/video/Films/.DS_Store</D:href><D:propstat><D:prop><D:resourcetype/></D:prop></D:propstat></D:response>
          <D:response><D:href>/video/Films/Raw Name [1080p].mp4</D:href><D:propstat><D:prop><D:resourcetype/></D:prop></D:propstat></D:response>
          <D:response><D:href>https://evil.example/video/Films/x.mkv</D:href><D:propstat><D:prop><D:resourcetype/></D:prop></D:propstat></D:response>
          <D:response><D:href>/photos/private.mkv</D:href><D:propstat><D:prop><D:resourcetype/></D:prop></D:propstat></D:response>
          <D:response><D:href>/video/Films/Deep/Nested/x.mkv</D:href><D:propstat><D:prop><D:resourcetype/></D:prop></D:propstat></D:response>
        </D:multistatus>
        """
        guard let parsed = NetworkSharePolicy.parseWebDAV(Data(body.utf8), directory: directory, root: root) else {
            check("a multistatus body parses", false); return
        }
        let shown = NetworkSharePolicy.visible(parsed)
        check("the folder itself, other hosts, other folders and grandchildren are dropped", parsed.count == 5)
        check("folders first, then videos; images and hidden files hidden",
              shown.map(\.name) == ["Dune Part Two (2024)", "Arrival.2016.1080p.mkv", "Raw Name [1080p].mp4"])
        check("display names and sizes come through", shown.first?.isFolder == true && shown[1].size == 8_123_456_789)
        check("a raw-space href still resolves inside the share",
              shown[2].url.absoluteString == "https://nas.local:5006/video/Films/Raw%20Name%20%5B1080p%5D.mp4")
        check("a non-WebDAV body is not a listing", NetworkSharePolicy.parseWebDAV(Data("<html><body>Login</body></html>".utf8), directory: directory, root: root) == nil)
        let lowercase = """
        <multistatus xmlns="DAV:"><response><href>/video/Films/a.mkv</href><propstat><prop><resourcetype/></prop></propstat></response></multistatus>
        """
        let entityBomb = """
        <?xml version="1.0"?><!DOCTYPE m [<!ENTITY a "aaaaaaaaaa"><!ENTITY b "&a;&a;&a;&a;&a;">]><multistatus xmlns="DAV:"><response><href>&b;</href></response></multistatus>
        """
        check("a body with a DOCTYPE or entities is refused before parsing",
              NetworkSharePolicy.parseWebDAV(Data(entityBomb.utf8), directory: directory, root: root) == nil)
        let utf16 = entityBomb.data(using: .utf16LittleEndian)!
        check("a UTF-16 body cannot slip a DOCTYPE past the scan",
              NetworkSharePolicy.parseWebDAV(utf16, directory: directory, root: root) == nil
                  && NetworkSharePolicy.parseWebDAV(Data([0xFF, 0xFE]) + utf16, directory: directory, root: root) == nil)
        check("unprefixed DAV namespaces parse too",
              NetworkSharePolicy.parseWebDAV(Data(lowercase.utf8), directory: directory, root: root)?.map(\.name) == ["a.mkv"])
    }

    static func webFolders() {
        let root = URL(string: "http://192.168.1.20:8080/media/")!
        let directory = root
        let nginx = """
        <html><head><title>Index of /media/</title></head><body><h1>Index of /media/</h1><hr><pre><a href="../">../</a>
        <a href="Shows/">Shows/</a>                                              12-Oct-2026 10:00       -
        <a href="The%20Matrix%20(1999).mkv">The Matrix (1999).mkv</a>              12-Oct-2026 10:00  4.2G
        <a href="notes.txt">notes.txt</a>
        </pre><hr></body></html>
        """
        check("nginx autoindex", NetworkSharePolicy.visible(NetworkSharePolicy.parseHTMLIndex(nginx, directory: directory, root: root)).map(\.name)
              == ["Shows", "The Matrix (1999).mkv"])
        let apache = """
        <table><tr><th><a href="?C=N;O=D">Name</a></th></tr>
        <tr><td><a href="/">Parent Directory</a></td></tr>
        <tr><td><a href="Movies/">Movies/</a></td></tr>
        <tr><td><a href="/media/clip.MP4">clip.MP4</a></td></tr>
        <tr><td><a href="http://other.example/media/x.mkv">x.mkv</a></td></tr>
        <tr><td><a href="Movies/inner.mkv">inner.mkv</a></td></tr></table>
        """
        check("Apache index: sort links, parent, other hosts and grandchildren are dropped",
              NetworkSharePolicy.visible(NetworkSharePolicy.parseHTMLIndex(apache, directory: directory, root: root)).map(\.name) == ["Movies", "clip.MP4"])
        let python = """
        <ul><li><a href="Season%201/">Season 1/</a></li><li><a href='E01.mkv'>E01.mkv</a></li><li><a href="E01.mkv">dup</a></li></ul>
        """
        let entries = NetworkSharePolicy.parseHTMLIndex(python, directory: directory, root: root)
        check("python http.server listing, single quotes, duplicates once",
              entries.map(\.name) == ["Season 1", "E01.mkv"] && entries[0].isFolder && entries[0].url.absoluteString.hasSuffix("/media/Season%201/"))
    }
}
