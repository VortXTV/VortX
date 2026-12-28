import Foundation

/// A provider may withdraw playback or recording at any playlist or segment read.
/// A recording-only veto still allows viewing and a multiview veto still allows recording.
enum LiveResponsePermissions {
    case multiview, recording

    func requiredValue(_ name: String) -> Bool? {
        switch name.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "") {
        case "canplay", "allowplayback", "playbackallowed", "playable", "canstream", "available", "isavailable",
             "visible", "isvisible", "regionallowed", "regionavailable", "availableinregion", "isavailableinregion":
            return true
        case "drm", "isdrm", "drmprotected", "isdrmprotected", "requiresdrm", "encrypted", "isencrypted",
             "protected", "isprotected", "copyprotected", "private", "isprivate", "blocked", "isblocked",
             "hidden", "ishidden", "geoblocked", "isgeoblocked", "regionblocked", "isregionblocked",
             "restricted", "isrestricted", "georestricted", "isgeorestricted", "regionrestricted",
             "isregionrestricted", "unavailable", "isunavailable":
            return false
        case "allowmultiview", "multiviewallowed", "multiview":
            return self == .multiview ? true : nil
        case "recordable", "isrecordable", "allowrecording", "allowtimeshift", "canrecord", "recordingallowed",
             "cantimeshift", "timeshiftallowed":
            return self == .recording ? true : nil
        case "norecord", "norecording":
            return self == .recording ? false : nil
        default:
            return nil
        }
    }

    func allows(_ headers: [String: String]) -> Bool {
        headers.allSatisfy { name, raw in
            let key = name.first == "x" || name.first == "X" ? String(name.dropFirst()) : name
            guard let expected = requiredValue(key) else { return true }
            return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == String(expected)
        }
    }
}
