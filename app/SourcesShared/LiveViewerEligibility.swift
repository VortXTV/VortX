import Foundation

extension LiveViewerLease {
    static var region: String {
        CatalogPreferences.shared.regionOverride ?? Locale.autoupdatingCurrent.region?.identifier ?? ""
    }

    /// Check the provider's entire listing, before the visible board merges duplicate
    /// stations. A denial applies only to that installation, channel type and ID.
    static func refusedChannels(in rows: [CoreBoardRow], recording: Bool = false, region: String? = nil, single: Bool = false) -> Set<String> {
        let country = (region ?? self.region).uppercased()
        var denied = Set<String>()
        for row in rows {
            let base = LiveGuideChannel.base(of: row)
            for meta in row.items where !permits(meta, recording: recording, country: country, single: single && !recording) {
                denied.insert(LiveGuideChannel(id: meta.id, type: meta.type, name: meta.name, logo: meta.logo,
                                               addonBase: base).stationKey)
            }
        }
        return denied
    }

    /// Aggregate counts across duplicate listings within the same installation.
    /// A portal may split its maximum and active count across different scopes.
    static func allowances(in rows: [CoreBoardRow], installed: [CoreDescriptor],
                           recording: Bool = false, singlePlayer: Bool = false) -> [String: CoreMeta.LiveAllowance] {
        var providers: [String: CoreMeta.LiveAllowance] = [:]
        for source in installed {
            var cap = source.liveAllowance ?? .init()
            if !LiveMultiviewDirect.supportsLabel(source.manifest.name) ||
                !LiveMultiviewDirect.supportsLabel(source.manifest.id ?? "") {
                cap.restrict(to: 0)
            }
            providers[source.transportUrl, default: .init()].merge(cap)
        }
        var result: [String: CoreMeta.LiveAllowance] = [:]
        for row in rows {
            let base = LiveGuideChannel.base(of: row)
            guard let provider = providers[base] else { continue }
            for meta in row.items {
                var cap = meta.liveAllowance
                cap.merge(provider)
                if !(singlePlayer && !recording ? cap.permitsSinglePlayback : cap.permits(recording: recording)) {
                    cap.restrict(to: 0)
                }
                guard cap.remaining != nil else { continue }
                let key = LiveGuideChannel(id: meta.id, type: meta.type, name: meta.name, logo: meta.logo,
                                           addonBase: base).stationKey
                result[key, default: .init()].merge(cap)
            }
        }
        return result
    }

    private static func permits(_ item: CoreMeta, recording: Bool, country: String, single: Bool) -> Bool {
        let hints = item.behaviorHints
        guard hints?.deniesLiveType != true,
              single ? item.liveAllowance.permitsSinglePlayback : item.liveAllowance.permits(recording: recording) else { return false }
        let refusals = [item.previewRestricted, item.previewIsRestricted, item.previewBlocked,
                        item.previewGeoBlocked, item.previewRegionBlocked, item.previewPrivate,
                        item.previewIsPrivate, item.previewHidden, item.previewIsHidden, item.previewUpcoming,
                        item.previewUnreleased, item.drm, item.isDrm, item.encrypted, item.protected]
            + (recording ? [item.noRecord, item.noRecording] : [])
        let grants = [item.previewLive, item.previewIsLive, item.snakeLiveFlag, item.previewVisible,
                      item.previewAvailable, item.previewRegionAvailable, item.previewAvailableInRegion,
                      item.previewIsReleased, item.canPlay, item.allowPlayback]
            + (recording ? [item.recordable, item.allowRecording, item.canRecord, item.recordingAllowed,
                            item.allowTimeShift, item.allowTimeshift] : single ? [] : [item.allowMultiview])
        guard refusals.allSatisfy({ $0 == nil || $0?.value == false }),
              grants.allSatisfy({ $0 == nil || $0?.value == true }) else { return false }
        func valid(_ code: String) -> Bool {
            code.utf8.count == 2 && code.utf8.allSatisfy { (65...90).contains($0) }
        }
        func permitsRegion(_ list: CoreMeta.PreviewFact<[String]>?, allow: Bool) -> Bool {
            guard let list else { return true }
            guard let codes = list.value, codes.count <= 256, valid(country),
                  codes.allSatisfy({ valid($0.uppercased()) }) else { return false }
            return codes.contains { $0.uppercased() == country } == allow
        }
        guard [item.previewAllowedRegions, item.previewAvailableRegions, hints?.allowedRegions,
               hints?.availableRegions].allSatisfy({ permitsRegion($0, allow: true) }),
              [item.previewBlockedRegions, hints?.blockedRegions].allSatisfy({ permitsRegion($0, allow: false) })
        else { return false }
        for link in item.links ?? [] {
            let category = link.category.lowercased().filter(\.isLetter)
            let value = link.name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            switch category {
            case "restricted", "isrestricted", "blocked", "geoblocked", "regionblocked", "private", "isprivate",
                 "hidden", "ishidden", "upcoming", "unreleased", "drm", "isdrm", "encrypted", "protected":
                if !["no", "false", "0"].contains(value) { return false }
            case "norecord", "norecording":
                if recording && !["no", "false", "0"].contains(value) { return false }
            case "recordable", "allowrecording", "canrecord", "recordingallowed", "allowtimeshift":
                if recording && !["yes", "true", "1"].contains(value) { return false }
            case "allowmultiview":
                if !recording && !single && !["yes", "true", "1"].contains(value) { return false }
            case "available", "availableinregion", "regionavailable", "visible", "islive", "live", "isreleased",
                 "canplay", "allowplayback":
                if !["yes", "true", "1"].contains(value) { return false }
            default: break
            }
        }
        return true
    }
}
