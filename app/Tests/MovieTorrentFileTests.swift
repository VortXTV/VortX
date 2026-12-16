// Compile with OwnerHistoryExactJSON.swift and MovieTorrentFile.swift. No listener or peers required.
import Foundation

@main
enum MovieTorrentFileTests {
    static func main() {
        let hash = String(repeating: "a", count: 40)
        let film = #"{"name":"Film.mkv","path":"Folder/Film.mkv","length":20}"#
        let other = #"{"name":"Other.mp4","length":30}"#
        var count = 0
        func expect(_ condition: Bool, _ note: String) {
            precondition(condition, note)
            count += 1
        }
        func files(_ rows: String, id: String? = nil, filename: String? = nil,
                   hint: String = "Release 1080p", magnet: Bool = false) -> [MovieTorrentFile] {
            let body = Data(#"{"infoHash":"\#(id ?? hash)","files":[\#(rows)]}"#.utf8)
            return MovieTorrentFile.checked(body, hash: hash, filename: filename, hint: hint, allowEpisodes: magnet)
        }
        let chosen = MovieTorrentFile.automatic(files(#"{"name":"Sample.mkv","length":5000},{"name":"note.srt","length":12},"# + film))
        expect(chosen?.id == 2 && chosen?.name == "Film.mkv", "original positions survive non-media and sample filtering")
        expect(MovieTorrentFile.automatic(files(film))?.id == 0, "single movie retains its first index")
        expect(MovieTorrentFile.automatic(files(film + "," + other)) == nil, "multiple movies require a choice")
        expect(MovieTorrentFile.automatic(files(film, filename: "Other.mkv")) == nil, "different filename")
        expect(files(film, id: String(repeating: "b", count: 40)).isEmpty, "different hash")
        expect(files(film + ",null," + other).isEmpty, "malformed sibling")
        for folder in ["Samples", "Sample2", "Teaser/Featurettes", "Trailer", "previews", "Bonus", "Extras",
                       "S01E02", "1x02", "Season.2.Episode.3", "Season 02/Episode 03", "..", "", "C:", #"\u202e"#] {
            expect(files(film.replacingOccurrences(of: "Folder", with: folder)).isEmpty, "unsafe or non-movie file")
        }
        expect(files(film.replacingOccurrences(of: "Folder", with: "S01E02"), magnet: true).count == 1,
               "a user-supplied magnet may be a season")
        expect(files(film.replacingOccurrences(of: "Folder", with: "2x3D")).count == 1, "a presentation label is not an episode")
        expect(files(film.replacingOccurrences(of: "Folder", with: "2x04E05")).isEmpty, "combined episodes remain excluded")
        for folder in ["720p", "1280x720", "1280×720", "720", "UHD", "４Ｋ", "2x4K.WEB", "2x720p"] {
            let rows = files(film.replacingOccurrences(of: "Folder", with: folder))
            expect(MovieTorrentFile.automatic(rows) == nil && rows.first?.name == "Film.mkv" &&
                rows.first?.quality.isEmpty == false, "quality mismatch requires a tap without disclosing a path")
        }
        expect(MovieTorrentFile.automatic(files(film, hint: "1080p 720 MB")) != nil, "size is not a resolution")
        for value in ["0", "-1", "1.0", "1e0", #""1""#, "true", #"1,"length":2"#, #"1,"index":1"#,
                      #"1,"fileIdx":"0""#, #"1,"offset":9223372036854775807"#] {
            expect(files(film.replacingOccurrences(of: ":20", with: ":" + value)).isEmpty, "unsupported integer claim")
        }
        expect(files(Array(repeating: film, count: 65).joined(separator: ",")).isEmpty, "no truncation of a large menu")
        expect(files(Array(repeating: #"{"name":"meta.txt","length":1}"#, count: 4097).joined(separator: ",")).isEmpty,
               "oversized manifest")
        expect(MovieTorrentFile.checked(Data(repeating: 32, count: 1_048_577), hash: hash).isEmpty, "byte cap")
        let provider = "https://provider.invalid/Key/manifest.json?id=A"
        let base = "https://provider.invalid/Key?id=A"
        func match(_ id: String, _ urls: [String]) -> String? {
            let data = try! JSONSerialization.data(withJSONObject: urls.map { ["transportUrl": $0] })
            return MovieFileInstallation.transport(for: id, in: data)
        }
        expect(match(provider, [provider]) == provider, "exact installed source")
        expect(match(base, [provider]) == provider, "the manifest suffix alone can differ")
        expect(match(base, [base, provider]) == nil, "ambiguous provider alias")
        expect(match(base, [provider, provider]) == nil, "duplicate provider")
        expect(match(base.lowercased(), [provider]) == nil, "case-sensitive configuration")
        expect(match(base + "B", [provider]) == nil, "changed query")
        expect(match(base, []) == nil, "removed provider")
        print("PASS \(count) movie-file checks")
    }
}
