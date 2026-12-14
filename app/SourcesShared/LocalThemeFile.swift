import Darwin
import Foundation
import SwiftUI

/// A picker belongs to one visit. Returning to the same profile can reload its
/// colours, but cannot revive a previous picker's Apply or Reset buttons.
struct LocalThemeVisit: Hashable, Sendable {
    let key: String
    let owner: UInt64
    let selection: UUID

    func load(defaults: UserDefaults = .standard) -> ThemeFileTheme? {
        guard let raw = defaults.string(forKey: LocalThemeFile.prefix + key),
              raw.utf8.count <= 2048, case .accepted(let theme, _) = ThemeFile.validate(raw),
              ThemeFile.encode(LocalThemeFile.native(theme)) == raw else { return nil }
        return theme
    }

    func save(_ theme: ThemeFileTheme?, current: Self?, defaults: UserDefaults = .standard) -> Bool {
        guard current == self else { return false }
        let setting = LocalThemeFile.prefix + key
        if let theme {
            let raw = ThemeFile.encode(LocalThemeFile.native(theme))
            guard case .accepted(let checked, _) = ThemeFile.validate(raw),
                  ThemeFile.encode(LocalThemeFile.native(checked)) == raw else { return false }
            defaults.set(raw, forKey: setting)
        } else {
            LocalThemeFile.remove(viewerKey: key, defaults: defaults)
        }
        return true
    }
}

enum LocalThemeFile {
    static let prefix = "vortx.localTheme.v1."

    static func remove(viewerKey: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: prefix + viewerKey)
    }

    #if os(iOS) || os(macOS)
    /// Only read a regular local file. Check the open descriptor and cap the
    /// actual read as well, since the file can grow after its size was checked.
    static func read(_ url: URL) -> ThemeFileResult {
        guard url.isFileURL else { return .refused(.unreadable) }
        let host = url.host(percentEncoded: false) ?? ""
        guard host.isEmpty || host == "localhost" else { return .refused(.unreadable) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let info = try url.resourceValues(forKeys: [.volumeIsLocalKey, .isRegularFileKey, .isSymbolicLinkKey,
                                                        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
            guard info.volumeIsLocal == true, info.isRegularFile == true, info.isSymbolicLink != true,
                  info.isUbiquitousItem != true || info.ubiquitousItemDownloadingStatus == .current ||
                    info.ubiquitousItemDownloadingStatus == .downloaded else { return .refused(.unreadable) }
            let fd = url.withUnsafeFileSystemRepresentation { path in
                guard let path else { return Int32(-1) }
                return open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            }
            guard fd >= 0 else { return .refused(.unreadable) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var file = stat()
            guard fstat(fd, &file) == 0, file.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return .refused(.unreadable) }
            guard file.st_size <= ThemeFile.maxFileBytes else { return .refused(.tooLarge) }
            var bytes = Data()
            while bytes.count <= ThemeFile.maxFileBytes {
                guard let chunk = try handle.read(upToCount: ThemeFile.maxFileBytes + 1 - bytes.count),
                      !chunk.isEmpty else { break }
                bytes.append(chunk)
            }
            return ThemeFile.validate(data: bytes)
        } catch {
            return .refused(.unreadable)
        }
    }
    #endif

    /// Only retain native presentation values. Apple uses the same ink on the
    /// base and brighter fills, so both have to meet the text contrast floor.
    static func native(_ theme: ThemeFileTheme) -> ThemeFileTheme {
        var result = theme
        result.name = ThemeFileCopy.untitledName
        result.author = nil
        result.webCss = nil
        result.depth = ThemeFile.defaultDepth
        result.cornerScale = ThemeFile.cornerScaleRange.defaultValue
        if let ink = ThemeFileColor.parse(theme.colors.onAccent), let bright = ThemeFileColor.parse(theme.colors.accentBright),
           ThemeFileColor.contrast(ink, bright) < ThemeFile.textContrastFloor {
            result.colors.accentBright = theme.colors.accent
        }
        return result
    }

    @MainActor static func appearance(_ theme: ThemeFileTheme, isCurrent: @escaping @MainActor () -> Bool) -> ThemeManager.LocalAppearance {
        func color(_ hex: String) -> Color {
            guard let rgb = ThemeFileColor.parse(hex) else { return .black }
            return Color(.sRGB, red: Double(rgb.r) / 255, green: Double(rgb.g) / 255, blue: Double(rgb.b) / 255)
        }
        let c = theme.colors
        return .init(accent: color(c.accent), bright: color(c.accentBright), onAccent: color(c.onAccent),
                     canvas: color(c.canvas), surface1: color(c.surface1), surface2: color(c.surface2),
                     surface3: color(c.surface3), hairline: color(c.hairline), focusRing: color(c.focusRing),
                     playerAccent: color(c.playerAccent), oled: theme.chrome == .oled,
                     textScale: theme.textScale, isCurrent: isCurrent)
    }
}
