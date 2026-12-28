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

    static func permitsOnDemand(_ item: CoreMeta, country: String) -> Bool {
        guard item.behaviorHints?.excludesGroupPicks != true, !item.excludesTitleSearch,
              item.liveAllowance.permitsOnDemand(in: country) else { return false }
        return permits(item, recording: false, country: country, single: true, onDemand: true)
    }

    private static func permits(_ item: CoreMeta, recording: Bool, country: String, single: Bool,
                                onDemand: Bool = false) -> Bool {
        let policy = item.liveAllowance
        if !onDemand {
            guard !policy.deniesLive, policy.permitsRegion(country),
                  single ? policy.permitsSinglePlayback : policy.permits(recording: recording) else { return false }
        }
        for link in item.links ?? [] {
            let category = link.category.lowercased().filter(\.isLetter)
            let value = link.name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if let expected = CoreMeta.LiveAllowance.playbackFlag(category) {
                guard (expected ? ["yes", "true", "1"] : ["no", "false", "0"]).contains(value) else { return false }
                continue
            }
            switch category {
            case "scheduled", "isscheduled", "hasscheduledvideos", "agerestricted", "isagerestricted", "explicit", "isexplicit",
                 "dismissed", "notinterested", "hiddenfromrecommendations", "spoiler", "isspoiler":
                if onDemand && !["no", "false", "0"].contains(value) { return false }
            case "agerating", "certification", "contentrating", "mpaa", "mpaarating", "rated",
                 "maturityrating", "maturity", "parentalrating":
                if onDemand && !CoreLink.eligibleCertificate(value) { return false }
            case "allowedregions", "availableregions", "blockedregions":
                guard value.utf8.count <= 1024 else { return false }
                let codes = value.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
                guard country.utf8.count == 2, codes.count <= 256,
                      codes.allSatisfy({ $0.utf8.count == 2 && $0.utf8.allSatisfy { (65...90).contains($0) } }),
                      codes.contains(country.uppercased()) == (category != "blockedregions") else { return false }
            case "norecord", "norecording":
                if recording && !["no", "false", "0"].contains(value) { return false }
            case "recordable", "allowrecording", "canrecord", "recordingallowed", "allowtimeshift":
                if recording && !["yes", "true", "1"].contains(value) { return false }
            case "allowmultiview":
                if !recording && !single && !["yes", "true", "1"].contains(value) { return false }
            case "islive", "live":
                if !(onDemand ? ["no", "false", "0"] : ["yes", "true", "1"]).contains(value) { return false }
            default: break
            }
        }
        return true
    }
}
