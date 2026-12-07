import Foundation
import Darwin

// Read the original metadata, without starting Spotlight indexing or trusting
// a potentially stale mdls index. Date Added is the native attribute backing
// NSURLAddedToDirectoryDateKey / kMDItemDateAdded on the current filesystem.
enum TimeSource: String, Codable, CaseIterable {
    case downloaded = "kMDItemDownloadedDate"
    case added = "kMDItemDateAdded"
    case birth = "filesystem-birth"
    case modified = "filesystem-mtime"
}
struct TimeField: Codable, Equatable {
    let status: String // valid, missing, invalid, failure
    let ns: Int64?
    let origin: String
    let reason: String
    static func missing(_ origin: String, _ reason: String = "absent") -> TimeField {
        TimeField(status: "missing", ns: nil, origin: origin, reason: reason)
    }
    static func failure(_ origin: String, _ reason: String) -> TimeField {
        TimeField(status: "failure", ns: nil, origin: origin, reason: reason)
    }
    static func invalid(_ origin: String, _ reason: String) -> TimeField {
        TimeField(status: "invalid", ns: nil, origin: origin, reason: reason)
    }
    static func checked(_ ns: Int64, _ origin: String) -> TimeField {
        guard ns > 0 else { return .invalid(origin, "nonpositive-date") }
        guard ns <= Int64(Date().timeIntervalSince1970 * 1e9) else { return .invalid(origin, "future-date") }
        return TimeField(status: "valid", ns: ns, origin: origin, reason: "")
    }
}
struct TimeEvidence: Codable, Equatable {
    var fields: [String: TimeField]
    subscript(_ source: TimeSource) -> TimeField {
        fields[source.rawValue] ?? .failure("metadata-provider", "missing-field")
    }
    func validated() -> TimeEvidence {
        var copy = self
        for source in TimeSource.allCases {
            let value = self[source]
            if value.status == "valid" {
                copy.fields[source.rawValue] = value.ns.map { .checked($0, value.origin) } ?? .invalid(value.origin, "missing-numeric-date")
            } else if !["missing", "failure", "invalid"].contains(value.status) {
                copy.fields[source.rawValue] = .invalid(value.origin, "unknown-status")
            }
        }
        return copy
    }
}
func encodedText<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(data: try encoder.encode(value), encoding: .utf8)!
}
func timeText(_ ns: Int64) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: Date(timeIntervalSince1970: Double(ns) / 1e9))
}
func readDownloadedDate(_ url: URL) -> TimeField {
    let key = "com.apple.metadata:kMDItemDownloadedDate"
    let count = getxattr(url.path, key, nil, 0, 0, XATTR_NOFOLLOW)
    if count < 0 {
        let code = errno
        if code == ENOATTR { return .missing(key) }
        if code == ENOTSUP { return .missing(key, "filesystem-unsupported") }
        return .failure(key, "getxattr errno=\(code)")
    }
    guard count > 0 && count <= 65_536 else { return .invalid(key, "invalid-attribute-size") }
    var data = Data(count: count)
    let read = data.withUnsafeMutableBytes { getxattr(url.path, key, $0.baseAddress, count, 0, XATTR_NOFOLLOW) }
    guard read == count else { return .failure(key, "attribute-changed-or-unreadable") }
    do {
        let value = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let dates: [Date]
        if let date = value as? Date { dates = [date] }
        else if let array = value as? [Any], !array.isEmpty, array.allSatisfy({ $0 is Date }) {
            dates = array.map { $0 as! Date }
        } else { return .invalid(key, "expected-date-or-nonempty-date-array") }
        // Reject the whole attribute if ANY date is malformed/future; do not
        // silently discard a bad entry and then claim an older date is reliable.
        var values = [Int64]()
        for date in dates {
            let seconds = date.timeIntervalSince1970
            guard seconds.isFinite, seconds > 0, seconds < Double(Int64.max / 1_000_000_000) else {
                return .invalid(key, "out-of-range-date")
            }
            let ns = Int64((seconds * 1e9).rounded())
            let checked = TimeField.checked(ns, key)
            guard checked.status == "valid" else { return checked }
            values.append(ns)
        }
        return .checked(values.max()!, key)
    } catch { return .invalid(key, "invalid-property-list") }
}
func readAddedDate(_ url: URL) -> TimeField {
    let origin = "ATTR_CMN_ADDEDTIME"
    var request = attrlist()
    request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    request.commonattr = attrgroup_t(ATTR_CMN_ADDEDTIME)
    var data = Data(count: 64)
    let result = data.withUnsafeMutableBytes {
        getattrlist(url.path, &request, $0.baseAddress, $0.count, UInt32(FSOPT_NOFOLLOW))
    }
    guard result == 0 else {
        let code = errno
        if code == ENOTSUP { return .missing(origin, "filesystem-unsupported") }
        return .failure(origin, "getattrlist errno=\(code)")
    }
    var length: UInt32 = 0
    var time = timespec()
    data.withUnsafeBytes { buffer in
        withUnsafeMutableBytes(of: &length) { _ = memcpy($0.baseAddress!, buffer.baseAddress!, 4) }
        withUnsafeMutableBytes(of: &time) { _ = memcpy($0.baseAddress!, buffer.baseAddress!.advanced(by: 4), MemoryLayout<timespec>.size) }
    }
    guard length >= 4 + MemoryLayout<timespec>.size else { return .failure(origin, "short-attribute-buffer") }
    if time.tv_sec == 0 && time.tv_nsec == 0 { return .missing(origin, "unset") }
    guard time.tv_sec > 0, time.tv_sec < Int64.max / 1_000_000_000,
          (0..<1_000_000_000).contains(time.tv_nsec) else { return .invalid(origin, "out-of-range-date") }
    return .checked(Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec), origin)
}
func readTimeEvidence(_ entry: Entry) -> TimeEvidence {
    TimeEvidence(fields: [
        TimeSource.downloaded.rawValue: readDownloadedDate(entry.url),
        TimeSource.added.rawValue: readAddedDate(entry.url),
        TimeSource.birth.rawValue: entry.state.birth > 0 ? .checked(entry.state.birth, "stat.st_birthtimespec") : .missing("stat.st_birthtimespec"),
        TimeSource.modified.rawValue: .checked(entry.state.mtime, "stat.st_mtimespec")
    ])
}
struct GroupTimeDecision {
    let source: TimeSource?
    let reason: String
    let fallback: String
}
func chooseGroupTime(_ evidence: [TimeEvidence]) -> GroupTimeDecision {
    // Failure is not absence. Invalid/failed acquisition data prevents a reliable
    // decision, even if a lower field happens to look usable.
    for source in TimeSource.allCases {
        if evidence.contains(where: { ["failure", "invalid"].contains($0[source].status) }) {
            return GroupTimeDecision(source: nil, reason: "unreliable-metadata:\(source.rawValue)", fallback: "")
        }
    }
    var unavailable = [String]()
    var tied = false
    // Compare a common RECEIPT date across the entire group. Preserved birth /
    // mtime can corroborate or conflict, but never establish receipt order.
    for source in [TimeSource.added, .downloaded] {
        let available = evidence.filter { $0[source].status == "valid" }.count
        if available == 0 { unavailable.append("absent-for-all:\(source.rawValue)"); continue }
        if available != evidence.count {
            unavailable.append("not-common-for-all:\(source.rawValue)")
            continue
        }
        let values = evidence.map { $0[source].ns! }
        guard let max = values.max(), values.filter({ $0 == max }).count == 1 else {
            tied = true
            unavailable.append("tied-newest:\(source.rawValue)")
            continue
        }
        // A strict reversal from ANY other observed source is a conflict.
        // Equal preserved birth/mtime values are neutral.
        for other in TimeSource.allCases where other != source {
            for i in evidence.indices {
                for j in evidence.indices where j > i {
                    guard let a = evidence[i][other].ns, let b = evidence[j][other].ns else { continue }
                    if (values[i] > values[j] && a < b) || (values[i] < values[j] && a > b) {
                        return GroupTimeDecision(source: nil, reason: "conflicting-order:\(source.rawValue):\(other.rawValue)", fallback: unavailable.joined(separator: ","))
                    }
                }
            }
        }
        return GroupTimeDecision(source: source, reason: "common-receipt-source", fallback: unavailable.isEmpty ? "none" : unavailable.joined(separator: ","))
    }
    return GroupTimeDecision(source: nil, reason: tied ? "ambiguous-newest-time" : "no-common-receipt-date", fallback: unavailable.joined(separator: ","))
}

// Persist BEFORE rename. If the process dies between the syscall and completion,
// a pending record makes the survivor ineligible for future duplicate cleanup.
struct RenameTimeRecord: Codable {
    let beforePath: String
    let afterPath: String
    let beforeIdentity: Snapshot
    var afterIdentity: Snapshot?
    let digest: String
    let source: String
    let selectedNS: Int64
    let effectiveBefore: TimeEvidence
    let observedBefore: TimeEvidence
    var observedAfter: TimeEvidence?
    var phase: String
}
func sameContentIdentity(_ a: Snapshot, _ b: Snapshot) -> Bool {
    a.device == b.device && a.inode == b.inode && a.birth == b.birth && a.size == b.size && a.mtime == b.mtime
}
