import Libmpv

/// The pinned mpv exposes this property as a NODE map, not slash-addressable subproperties.
/// Copy only typed numeric fields before freeing the native node; no source metadata escapes.
struct MPVDemuxerCacheSnapshot {
    enum Status: Equatable {
        case available
        case unavailable
        case readError(Int32)
        case malformed
    }
    let status: Status
    private var integers: [String: Int] = [:]
    private var doubles: [String: Double] = [:]
    private var flags: [String: Bool] = [:]

    private(set) var meterRanges: [(Double, Double)] = []

    static func read(from handle: OpaquePointer, includeMeterData: Bool = false) -> Self {
        var node = mpv_node()
        let result = mpv_get_property(handle, "demuxer-cache-state", MPV_FORMAT_NODE, &node)
        guard result >= 0 else {
            return Self(status: result == MPV_ERROR_PROPERTY_UNAVAILABLE.rawValue ? .unavailable : .readError(result))
        }
        defer { mpv_free_node_contents(&node) }
        return Self(node: node, includeMeterData: includeMeterData)
    }

    init(status: Status) { self.status = status }

    init(node: mpv_node, includeMeterData: Bool = false) {
        guard node.format == MPV_FORMAT_NODE_MAP, let list = node.u.list,
              list.pointee.num >= 0, list.pointee.num <= 128,
              list.pointee.num == 0 || (list.pointee.keys != nil && list.pointee.values != nil) else {
            self.init(status: .malformed)
            return
        }
        self.init(status: .available)
        var seen = Set<String>()
        for index in 0..<Int(list.pointee.num) {
            guard let keyPointer = list.pointee.keys[index] else { continue }
            let key = String(cString: keyPointer)
            // Duplicate native fields cannot certify a counter or a transport condition.
            guard seen.insert(key).inserted else {
                integers[key] = nil; doubles[key] = nil; flags[key] = nil
                if key == "seekable-ranges" { meterRanges.removeAll() }
                continue
            }
            let value = list.pointee.values[index]
            switch key {
            case "raw-input-rate" where includeMeterData,
                 "fw-bytes", "debug-low-level-seeks", "debug-byte-level-seeks":
                if value.format == MPV_FORMAT_INT64, value.u.int64 >= 0,
                   let integer = Int(exactly: value.u.int64) { integers[key] = integer }
            case "debug-seeking":
                if value.format == MPV_FORMAT_DOUBLE, value.u.double_.isFinite { doubles[key] = value.u.double_ }
            case "underrun", "idle", "eof", "eof-cached":
                if value.format == MPV_FORMAT_FLAG, value.u.flag == 0 || value.u.flag == 1 {
                    flags[key] = value.u.flag == 1
                }
            case "seekable-ranges":
                if let start = Self.earliestRangeStart(value) { doubles["seekable-start"] = start }
                if includeMeterData { meterRanges = Self.readMeterRanges(value) }
            default: break
            }
        }
    }

    /// The earliest `start` of the cached seekable ranges, so a seek before it is known to leave the cache.
    private static func earliestRangeStart(_ value: mpv_node) -> Double? {
        guard value.format == MPV_FORMAT_NODE_ARRAY, let ranges = value.u.list,
              ranges.pointee.num > 0, ranges.pointee.num <= 64, let entries = ranges.pointee.values else { return nil }
        var earliest: Double?
        for index in 0..<Int(ranges.pointee.num) {
            let range = entries[index]
            guard range.format == MPV_FORMAT_NODE_MAP, let map = range.u.list,
                  map.pointee.num > 0, map.pointee.num <= 8,
                  let keys = map.pointee.keys, let values = map.pointee.values else { continue }
            for field in 0..<Int(map.pointee.num) {
                guard let key = keys[field], String(cString: key) == "start" else { continue }
                let start = values[field]
                if start.format == MPV_FORMAT_DOUBLE, start.u.double_.isFinite {
                    earliest = min(earliest ?? start.u.double_, start.u.double_)
                }
            }
        }
        return earliest
    }

    /// Kept separate from the normal seek witness. A meter needs two finite,
    /// unambiguous endpoints and only runs when the playback panel is open.
    private static func readMeterRanges(_ value: mpv_node) -> [(Double, Double)] {
        guard value.format == MPV_FORMAT_NODE_ARRAY, let ranges = value.u.list,
              (1...64).contains(ranges.pointee.num), let entries = ranges.pointee.values else { return [] }
        return (0..<Int(ranges.pointee.num)).compactMap { index in
            let range = entries[index]
            guard range.format == MPV_FORMAT_NODE_MAP, let map = range.u.list,
                  (1...8).contains(map.pointee.num), let keys = map.pointee.keys,
                  let values = map.pointee.values else { return nil }
            var start: Double?, end: Double?
            for field in 0..<Int(map.pointee.num) {
                guard let name = keys[field] else { return nil }
                let key = String(cString: name)
                guard key == "start" || key == "end" else { continue }
                let number = values[field]
                guard number.format == MPV_FORMAT_DOUBLE, number.u.double_.isFinite else { return nil }
                if key == "start", start == nil { start = number.u.double_ }
                else if key == "end", end == nil { end = number.u.double_ }
                else { return nil }
            }
            guard let start, let end, start < end else { return nil }
            return (start, end)
        }
    }

    /// On a failed range request, mpv can echo the requested time before its player EOF flag
    /// changes. Reject only explicit terminal evidence. An ordinary cache underrun, a real
    /// cached end and an unavailable field cannot establish this failure.
    var contradictsSeekRestart: Bool {
        flag("eof") == true && flag("idle") == true && integer("fw-bytes") == 0 && flag("eof-cached") == false
    }

    func integer(_ key: String) -> Int? { integers[key] }
    func double(_ key: String) -> Double? { doubles[key] }
    func flag(_ key: String) -> Bool? { flags[key] }
}
