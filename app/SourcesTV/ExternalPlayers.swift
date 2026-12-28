#if canImport(UIKit)
import UIKit
#else
import Foundation
#endif

/// Hand the playing stream off to another installed player app via its URL scheme.
///
/// tvOS supports custom URL schemes the same way iOS does (UIApplication.open +
/// LSApplicationQueriesSchemes in Info.plist). The menu prefers the players it can
/// actually detect as installed (canOpenURL, which needs the scheme declared in
/// Info-tvOS.plist), but if it detects none it falls back to showing the whole
/// curated list so the user is never stuck with an empty menu and can try whichever
/// player they have. Torrent playback is excluded by the caller: its URL points at
/// this app's embedded server, which suspends with the app, so a handed-off torrent
/// would die seconds after the switch.
enum ExternalPlayers {
    struct Player: Identifiable, Sendable {
        let name: String
        let scheme: String                       // bare scheme for the canOpenURL probe
        fileprivate let launch: (@Sendable (URL, PlaybackMeta?, ExternalSubtitle?) -> URL?)?
        var id: String { name }
        var isVidHub: Bool { scheme == VidHubHandoff.scheme }
        var acceptsPublicSubtitles: Bool { scheme == "infuse" || scheme == "nativeplayer" || isVidHub }
    }

    /// Curated tvOS players that expose a URL-scheme handoff, preferred order. Keep the
    /// scheme list in sync with LSApplicationQueriesSchemes in Info-tvOS.plist or
    /// canOpenURL silently reports them as not installed.
    static let candidates: [Player] = [
        Player(name: "Infuse", scheme: "infuse",
               launch: { stream, metadata, _ in InfuseDeepLink.playURL(stream: stream, metadata: metadata) }),
        Player(name: VidHubHandoff.name, scheme: VidHubHandoff.scheme, launch: nil),
        Player(name: "Native Player", scheme: "nativeplayer",
               launch: { stream, metadata, subtitle in
                   nativePlayerURL(stream, title: metadata?.name, subtitle: subtitle)
               }),
        Player(name: "VLC", scheme: "vlc-x-callback",
               launch: { stream, _, _ in
                   encoded(stream).flatMap { URL(string: "vlc-x-callback://x-callback-url/stream?url=\($0)") }
               }),
        Player(name: "Sen Player", scheme: "senplayer",
               launch: { stream, _, _ in
                   encoded(stream).flatMap { URL(string: "senplayer://x-callback-url/play?url=\($0)") }
               }),
        Player(name: "OutPlayer", scheme: "outplayer",
               launch: { stream, _, _ in
                   encoded(stream).flatMap { URL(string: "outplayer://\($0)") }
               }),
        Player(name: "nPlayer", scheme: "nplayer-stremiox",
               launch: { stream, _, _ in
                   encoded(stream).flatMap { URL(string: "nplayer-stremiox://weblink?action=addotgo&url=\($0)") }
               }),
        Player(name: "MX Player", scheme: "mxplayer",
               launch: { stream, _, _ in
                   encoded(stream).flatMap { URL(string: "mxplayer://\($0)") }
               }),
    ]

    /// Players detected as installed via canOpenURL.
    @MainActor
    static func detected() -> [Player] {
        candidates.filter {
            guard let url = URL(string: "\($0.scheme)://") else { return false }
            return UIApplication.shared.canOpenURL(url)
        }
    }

    /// Keep the established players selectable after a missed tvOS probe.
    /// VidHub requires a handler before its anonymous network check can run.
    @MainActor
    static func menu() -> [Player] {
        let installed = detected()
        let installedIDs = Set(installed.map(\.id))
        return installed + candidates.filter { !$0.isVidHub && !installedIDs.contains($0.id) }
    }

    /// True when this player is detected as installed (so the menu can mark untested rows).
    @MainActor
    static func isInstalled(_ player: Player) -> Bool {
        guard let url = URL(string: "\(player.scheme)://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    /// UserDefaults key for the user's chosen default player (stores `Player.id`, the name; "" or an
    /// unknown id == the built-in libmpv player). Settings binds an @AppStorage Picker to this.
    static let defaultKey = "stremiox.player.tvDefaultPlayer"

    /// A missing VidHub installation falls back to the built-in player.
    /// Keep the stored preference intact in case the app is reinstalled.
    @MainActor static func defaultPlayer() -> Player? {
        guard let id = UserDefaults.standard.string(forKey: defaultKey),
              let player = candidates.first(where: { $0.id == id }),
              !player.isVidHub || isInstalled(player) else { return nil }
        return player
    }

    /// Only Infuse registers a return. VidHub can resume without a callback.
    @MainActor @discardableResult
    static func open(_ streamURL: URL, in player: Player, metadata: PlaybackMeta? = nil,
                     startSeconds: Double? = nil, durationSeconds: Double? = nil,
                     source: CoreStream? = nil, subtitle: ExternalSubtitle? = nil,
                     isCurrent: @escaping @MainActor @Sendable () -> Bool = { true },
                     completion: @escaping @MainActor @Sendable (Bool) -> Void = { _ in }) -> Bool {
        guard isCurrent() else { return false }
        if player.isVidHub {
            return VidHubHandoff.open(streamURL, source: source, metadata: metadata, startSeconds: startSeconds,
                                     subtitle: subtitle, isCurrent: isCurrent, installed: { isInstalled(player) },
                                     launch: { UIApplication.shared.open($0, options: [:], completionHandler: $1) },
                                     completion: completion)
        }
        if player.scheme == "infuse" {
            let viewer = InfuseReturnCoordinator.captureViewer()
            Task { @MainActor in
                guard viewer(), isCurrent() else { return }
                guard let prepared = await InfuseReturnCoordinator.launchURL(
                    stream: streamURL, meta: metadata, startSeconds: startSeconds, durationSeconds: durationSeconds,
                    subtitle: subtitle) else {
                    if viewer(), isCurrent() { completion(false) }
                    return
                }
                guard viewer(), isCurrent() else {
                    InfuseReturnCoordinator.abandon(prepared)
                    return
                }
                guard subtitle?.isFresh(at: Date().timeIntervalSinceReferenceDate) != false else {
                    InfuseReturnCoordinator.abandon(prepared)
                    completion(false)
                    return
                }
                let launched = await UIApplication.shared.open(prepared.url)
                if !launched { InfuseReturnCoordinator.abandon(prepared) }
                guard viewer(), isCurrent() else { return }
                completion(launched)
            }
            return true
        }
        guard subtitle == nil || player.acceptsPublicSubtitles,
              let url = player.launch?(streamURL, metadata, subtitle) else { completion(false); return false }
        UIApplication.shared.open(url, options: [:]) { launched in
            Task { @MainActor in
                guard isCurrent() else { return }
                completion(launched)
            }
        }
        return true
    }

    /// Native Player takes the exact stream address, an optional title and a public subtitle.
    /// Escape each nested value once, including literal plus signs and existing percent escapes.
    private static func nativePlayerURL(_ stream: URL, title: String?, subtitle: ExternalSubtitle?) -> URL? {
        guard stream.user == nil, stream.password == nil, ReceiverURLPolicy.permitsExternalHandoff(stream),
              stream.port.map({ (1...65535).contains($0) }) ?? true,
              subtitle?.isFresh(at: Date().timeIntervalSinceReferenceDate) != false else { return nil }
        var fields = [("url", stream.absoluteString)]
        if let name = title?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            fields.append(("name", name))
        }
        if let subtitle { fields.append(("sub", subtitle.url.absoluteString)) }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        var query: [String] = []
        for (key, value) in fields {
            guard let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
            query.append("\(key)=\(encoded)")
        }
        return URL(string: "nativeplayer://play?" + query.joined(separator: "&"))
    }

    private static func encoded(_ url: URL) -> String? {
        url.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
    }
}
