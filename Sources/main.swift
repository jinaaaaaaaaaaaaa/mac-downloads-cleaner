import Foundation
import CryptoKit
import Darwin

// No package dependencies. All filesystem mutations of user data are confined
// to native Trash and RENAME_EXCL; there is no permanent-delete operation.
struct Config: Codable {
    var target: String
    var dryRun: Bool
    var recursive: Bool
    var stabilitySeconds: Double
    var recheckSeconds: Double
    var cleanupOldInstallers: Bool
    var installerRetentionDays: Double
    var automaticSuffixPatterns: [String]
    var temporarySuffixes: [String]
    var scheduleHour: Int
    var scheduleMinute: Int
    var logMaxBytes: Int
    var logBackups: Int
    func validate() throws {
        guard stabilitySeconds >= 600, recheckSeconds >= 0,
              recheckSeconds <= 60, installerRetentionDays >= 0,
              (0...23).contains(scheduleHour), (0...59).contains(scheduleMinute),
              logMaxBytes >= 1024, (1...20).contains(logBackups) else {
            throw Failure("Invalid configuration (stability must be at least 600 seconds)")
        }
        for p in automaticSuffixPatterns {
            let regex = try NSRegularExpression(pattern: p)
            guard regex.numberOfCaptureGroups == 2 else {
                throw Failure("Suffix patterns need two capture groups: base and extension")
            }
        }
    }
}
struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
func expand(_ path: String) -> URL {
    let raw = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
    // Foundation enumeration may return /private/tmp while standardizedFileURL
    // returns /tmp. realpath gives one identity for locks, parents and cache keys.
    func canonical(_ url: URL) -> URL {
        if let p = realpath(url.path, nil) {
            defer { free(p) }
            return URL(fileURLWithPath: String(cString: p))
        }
        if url.path == "/" { return url }
        return canonical(url.deletingLastPathComponent()).appendingPathComponent(url.lastPathComponent)
    }
    return canonical(raw)
}
func nanos(_ t: timespec) -> Int64 { Int64(t.tv_sec) * 1_000_000_000 + Int64(t.tv_nsec) }
struct Snapshot: Codable, Equatable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let mtime: Int64
    let ctime: Int64
    let birth: Int64
    let mode: UInt16
    let links: UInt16
    let flags: UInt32
    init(_ s: stat) {
        device = s.st_dev; inode = s.st_ino; size = s.st_size
        mtime = nanos(s.st_mtimespec); ctime = nanos(s.st_ctimespec)
        birth = nanos(s.st_birthtimespec); mode = s.st_mode
        links = s.st_nlink; flags = s.st_flags
    }
    // Used ONLY for the optional age-based installer policy, never duplicate order.
    var creation: Int64 { birth > 0 ? birth : mtime }
}
func snapshot(_ url: URL) throws -> Snapshot {
    var s = stat()
    guard lstat(url.path, &s) == 0 else { throw Failure("lstat: \(url.path): \(String(cString: strerror(errno)))") }
    return Snapshot(s)
}
struct Entry { let url: URL; let state: Snapshot }
struct CacheItem: Codable { let state: Snapshot; let digest: String }
struct ScheduleState: Codable { let slot: Double; let mode: String; let fingerprint: String }
struct Options {
    var config = "config.json"
    var state = ".state"
    var apply = false
    var dry = false
    var scheduled = false
    var sandbox: URL?
    var testTrash: URL?
    var report: URL?
    var timeFixtures: URL? // Isolated tests only; rejected without a sandbox.
    init() throws {
        var args = Array(CommandLine.arguments.dropFirst())
        while !args.isEmpty {
            let arg = args.removeFirst()
            func value() throws -> String {
                guard !args.isEmpty else { throw Failure("Missing value for \(arg)") }
                return args.removeFirst()
            }
            switch arg {
            case "--config": config = try value()
            case "--state-dir": state = try value()
            case "--apply": apply = true
            case "--dry-run": dry = true
            case "--scheduled": scheduled = true
            case "--sandbox-root": sandbox = expand(try value())
            case "--test-trash": testTrash = expand(try value())
            case "--report": report = expand(try value())
            case "--time-fixtures": timeFixtures = expand(try value())
            case "--help":
                print("downloads-cleaner --config PATH --state-dir PATH [--dry-run | --apply] [--scheduled] [--report PATH]\nTest only: --sandbox-root PATH --test-trash PATH")
                exit(0)
            default: throw Failure("Unknown argument: \(arg)")
            }
        }
        guard !(apply && dry) else { throw Failure("Choose --apply OR --dry-run") }
    }
}
final class Logger {
    let url: URL; let config: Config
    let formatter = ISO8601DateFormatter()
    var events = [[String: String]]()
    var errors = 0
    init(_ url: URL, _ config: Config) { self.url = url; self.config = config }
    func emit(_ kind: String, _ details: [String: String] = [:]) throws {
        var event = details
        event["event"] = kind; event["time"] = formatter.string(from: Date())
        if kind == "error" { errors += 1 }
        events.append(event)
        let data = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys, .withoutEscapingSlashes]) + Data([10])
        let fm = FileManager.default
        if let s = try? snapshot(url), s.size + Int64(data.count) > Int64(config.logMaxBytes) {
            for i in stride(from: config.logBackups, through: 1, by: -1) {
                let dst = URL(fileURLWithPath: url.path + ".\(i)")
                let src = i == 1 ? url : URL(fileURLWithPath: url.path + ".\(i - 1)")
                // Rotation only replaces this program's own bounded log files.
                if fm.fileExists(atPath: src.path) {
                    _ = rename(src.path, dst.path)
                }
            }
        }
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure("Cannot open log: \(url.path)") }
        defer { close(fd) }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                guard n > 0 else { throw Failure("Cannot write log") }
                offset += n
            }
        }
        print(String(data: data, encoding: .utf8)!)
    }
}
final class Cleaner {
    let options: Options; let config: Config; let target: URL; let stateDir: URL
    let dry: Bool; let logger: Logger
    var cache = [String: CacheItem]()
    var nextCache = [String: CacheItem]()
    var scanned = 0; var hashed = 0; var cacheHits = 0; var groups = 0
    var trashed = 0; var renamed = 0; var comparedBytes: Int64 = 0
    var lockFD: Int32 = -1
    var timeFixtures = [String: TimeEvidence]()
    var renameHistory = [String: RenameTimeRecord]()
    var resultNotifications: ResultNotifications?
    let fm = FileManager.default
    init(_ options: Options) throws {
        self.options = options
        config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: expand(options.config)))
        try config.validate()
        target = expand(config.target)
        stateDir = expand(options.state)
        dry = options.dry || (!options.apply && config.dryRun)
        let realDownloads = expand("~/Downloads")
        let rawTarget = URL(fileURLWithPath: (config.target as NSString).expandingTildeInPath)
        guard try snapshot(rawTarget).mode & UInt16(S_IFMT) == UInt16(S_IFDIR) else {
            throw Failure("Target must be a directory, never a symbolic link")
        }
        if let sandbox = options.sandbox {
            let root = sandbox.path
            let real = realDownloads.path
            guard root != "/", root != fm.homeDirectoryForCurrentUser.path,
                  root != real, !root.hasPrefix(real + "/"),
                  !real.hasPrefix(root + "/"),
                  target.path.hasPrefix(root + "/") else {
                throw Failure("Sandbox target must be strictly inside a separate test directory")
            }
            guard options.testTrash != nil else {
                throw Failure("Sandbox runs require --test-trash; macOS Trash is never used for tests")
            }
            if let trash = options.testTrash {
                guard trash.path.hasPrefix(root + "/"),
                      trash.path != target.path, !trash.path.hasPrefix(target.path + "/") else {
                    throw Failure("Test trash must be inside sandbox and outside target")
                }
            }
        } else {
            guard target == realDownloads, options.testTrash == nil else {
                throw Failure("Production target is restricted to ~/Downloads; custom targets require --sandbox-root")
            }
        }
        let ts = try snapshot(target)
        guard ts.mode & UInt16(S_IFMT) == UInt16(S_IFDIR) else { throw Failure("Target is not a real directory") }
        guard stateDir != target, !stateDir.path.hasPrefix(target.path + "/") else {
            throw Failure("Logs, cache and reports must be outside the target directory")
        }
        if let report = options.report, report == target || report.path.hasPrefix(target.path + "/") {
            throw Failure("Logs, cache and reports must be outside the target directory")
        }
        if let fixtures = options.timeFixtures {
            guard let sandbox = options.sandbox, fixtures.path.hasPrefix(sandbox.path + "/"),
                  !fixtures.path.hasPrefix(target.path + "/") else {
                throw Failure("Time fixtures require an isolated sandbox and must be outside its Downloads")
            }
        }
        try fm.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        logger = Logger(stateDir.appendingPathComponent("cleaner.jsonl"), config)
    }
    deinit { if lockFD >= 0 { flock(lockFD, LOCK_UN); close(lockFD) } }
    func acquireLock() throws -> Bool {
        // Lock identity is shared by ALL configurations/state directories of this target.
        let digest = SHA256.hash(data: Data(target.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let lock = fm.temporaryDirectory.appendingPathComponent("downloads-cleaner-\(getuid())-\(digest).lock")
        lockFD = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lockFD >= 0 else { throw Failure("Cannot open process lock") }
        var s = stat()
        guard fstat(lockFD, &s) == 0, s.st_uid == getuid(), s.st_nlink == 1,
              s.st_mode & UInt16(S_IFMT) == UInt16(S_IFREG) else { throw Failure("Unsafe lock file") }
        if flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            if errno == EWOULDBLOCK { print("Another cleaner is running; skipped."); return false }
            throw Failure("Cannot acquire lock")
        }
        // Never unlink a flock file: replacing its inode would break mutual exclusion.
        return true
    }
    func ancestorIsSafe(_ url: URL) -> Bool {
        var parent = url.deletingLastPathComponent()
        while parent.path.hasPrefix(target.path) {
            guard let s = try? snapshot(parent), s.mode & UInt16(S_IFMT) == UInt16(S_IFDIR) else { return false }
            if parent == target { return true }
            parent.deleteLastPathComponent()
        }
        return false
    }
    func eligible(_ url: URL, _ s: Snapshot) -> String? {
        if url.lastPathComponent.hasPrefix(".") { return "hidden" }
        if config.temporarySuffixes.contains(where: { url.lastPathComponent.lowercased().hasSuffix($0.lowercased()) }) { return "temporary-download" }
        if s.mode & UInt16(S_IFMT) != UInt16(S_IFREG) { return "not-regular-file" }
        if s.links != 1 { return "hard-link" }
        if s.flags & (UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE) | 0x40000000) != 0 { return "immutable-or-cloud-placeholder" }
        if Date().timeIntervalSince1970 - Double(s.mtime) / 1e9 < config.stabilitySeconds { return "modified-within-stability-window" }
        if s.birth > Int64(Date().timeIntervalSince1970 * 1e9) { return "future-creation-time" }
        if s.birth > 0 && Date().timeIntervalSince1970 - Double(s.birth) / 1e9 < config.stabilitySeconds { return "created-within-stability-window" }
        // Received files can preserve BOTH birth and mtime from their source.
        // Always check current receipt attributes too, including before mutations.
        // Use raw dates here: our rename history corrects ordering, not this
        // conservative ten-minute protection window.
        for (source, field) in [(TimeSource.added, readAddedDate(url)), (.downloaded, readDownloadedDate(url))] {
            if ["failure", "invalid"].contains(field.status) {
                return "unreliable-receipt-time:\(source.rawValue):\(field.reason)"
            }
            if let ns = field.ns, Date().timeIntervalSince1970 - Double(ns) / 1e9 < config.stabilitySeconds {
                return "received-within-stability-window:\(source.rawValue)"
            }
        }
        // aria2 and similar tools may keep a mature final-name file with a sidecar.
        for suffix in config.temporarySuffixes {
            if (try? snapshot(URL(fileURLWithPath: url.path + suffix))) != nil { return "download-sidecar" }
        }
        if !ancestorIsSafe(url) { return "unsafe-parent" }
        return nil
    }
    func valid(_ entry: Entry) -> Bool {
        guard let s = try? snapshot(entry.url), s == entry.state else { return false }
        return eligible(entry.url, s) == nil
    }
    func scan(_ directory: URL) throws -> [Entry] {
        var entries = [Entry]()
        for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
            do {
                let s = try snapshot(url)
                scanned += 1
                if s.mode & UInt16(S_IFMT) == UInt16(S_IFDIR), config.recursive,
                   !url.lastPathComponent.hasPrefix("."),
                   !config.temporarySuffixes.contains(where: { url.lastPathComponent.lowercased().hasSuffix($0.lowercased()) }),
                   ancestorIsSafe(url.appendingPathComponent("probe")),
                   !(try url.resourceValues(forKeys: [.isPackageKey]).isPackage ?? false) {
                    entries += try scan(url)
                } else if let reason = eligible(url, s) {
                    try logger.emit("skip", ["path": url.path, "reason": reason])
                } else { entries.append(Entry(url: url, state: s)) }
            } catch { try logger.emit("error", ["path": url.path, "reason": "\(error)"]) }
        }
        return entries
    }
    func readHandle(_ entry: Entry) throws -> FileHandle {
        guard valid(entry) else { throw Failure("File changed or became unsafe: \(entry.url.path)") }
        let fd = open(entry.url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure("Cannot open: \(entry.url.path)") }
        var s = stat()
        guard fstat(fd, &s) == 0, Snapshot(s) == entry.state,
              flock(fd, LOCK_SH | LOCK_NB) == 0 else {
            close(fd); throw Failure("File changed or locked: \(entry.url.path)")
        }
        _ = fcntl(fd, F_NOCACHE, 1)
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    func hash(_ entry: Entry) throws -> String {
        if let item = cache[entry.url.path], item.state == entry.state, valid(entry) {
            cacheHits += 1; nextCache[entry.url.path] = item; return item.digest
        }
        let handle = try readHandle(entry)
        defer { try? handle.close() }
        var hash = SHA256(); var count: Int64 = 0
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            hash.update(data: data); count += Int64(data.count)
        }
        guard count == entry.state.size, valid(entry) else { throw Failure("Changed while hashing: \(entry.url.path)") }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        hashed += 1; nextCache[entry.url.path] = CacheItem(state: entry.state, digest: digest)
        return digest
    }
    func equalBytes(_ a: Entry, _ b: Entry) throws -> Bool {
        let ah = try readHandle(a); defer { try? ah.close() }
        let bh = try readHandle(b); defer { try? bh.close() }
        var count: Int64 = 0
        while true {
            let x = try ah.read(upToCount: 1_048_576) ?? Data()
            let y = try bh.read(upToCount: 1_048_576) ?? Data()
            if x != y { return false }
            if x.isEmpty { break }
            count += Int64(x.count)
        }
        comparedBytes += count * 2
        return count == a.state.size && valid(a) && valid(b)
    }
    func trash(_ entry: Entry, reason: String) throws {
        guard valid(entry) else { throw Failure("Changed before trash: \(entry.url.path)") }
        if dry { try logger.emit("would-trash", ["path": entry.url.path, "reason": reason]); return }
        if let testTrash = options.testTrash {
            try fm.createDirectory(at: testTrash, withIntermediateDirectories: true)
            let dst = testTrash.appendingPathComponent(UUID().uuidString + "-" + entry.url.lastPathComponent)
            guard renamex_np(entry.url.path, dst.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure("Test trash failed") }
            resultNotifications?.record(entry, reason: reason, destination: dst.path)
            try logger.emit("trashed", ["path": entry.url.path, "destination": dst.path, "reason": reason])
        } else {
            var result: NSURL?
            try fm.trashItem(at: entry.url, resultingItemURL: &result)
            resultNotifications?.record(entry, reason: reason, destination: result?.path ?? "macOS Trash")
            try logger.emit("trashed", ["path": entry.url.path, "destination": result?.path ?? "macOS Trash", "reason": reason])
        }
        trashed += 1
    }
    func normalizedDestination(_ keep: Entry, _ group: [Entry]) throws -> URL? {
        let name = keep.url.lastPathComponent
        let ns = name as NSString
        for pattern in config.automaticSuffixPatterns {
            let regex = try NSRegularExpression(pattern: pattern)
            guard let m = regex.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)),
                  m.range.location == 0, m.range.length == ns.length else { continue }
            let base = ns.substring(with: m.range(at: 1))
            let ext = m.range(at: 2).location == NSNotFound ? "" : ns.substring(with: m.range(at: 2))
            let dst = keep.url.deletingLastPathComponent().appendingPathComponent(base + ext)
            // Evidence must be a same-directory original IN this identical-content group.
            // Swift String equality handles canonical Unicode equivalence (NFC /
            // NFD) used by macOS filenames; URL equality can compare encodings.
            if group.contains(where: { $0.url.path == dst.path && $0.url.path != keep.url.path }) { return dst }
        }
        return nil
    }
    func observedTimes(_ entry: Entry) -> TimeEvidence {
        (timeFixtures[entry.url.path] ?? readTimeEvidence(entry)).validated()
    }
    func historyKey(_ state: Snapshot) -> String { "\(state.device):\(state.inode)" }
    func saveHistory() throws {
        try JSONEncoder().encode(renameHistory).write(to: stateDir.appendingPathComponent("rename-history.json"), options: .atomic)
    }
    func effectiveTimes(_ entry: Entry, raw: TimeEvidence, digest: String) throws -> TimeEvidence {
        guard let record = renameHistory[historyKey(entry.state)] else { return raw }
        guard !TimeSource.allCases.contains(where: { ["failure", "invalid"].contains(raw[$0].status) }) else {
            throw Failure("rename-history-current-metadata-unreliable:\(entry.url.path)")
        }
        // A different inode generation/content cannot inherit an earlier file's time.
        guard sameContentIdentity(record.beforeIdentity, entry.state), record.digest == digest else {
            throw Failure("rename-history-identity-or-content-changed:\(entry.url.path)")
        }
        guard record.phase == "complete", record.afterPath == entry.url.path,
              let after = record.afterIdentity, sameContentIdentity(after, entry.state),
              record.observedAfter == raw else {
            throw Failure("rename-history-pending-or-metadata-changed:\(entry.url.path)")
        }
        try logger.emit("rename-time-restored", ["path": entry.url.path, "source": record.source,
                                               "selectedTime": timeText(record.selectedNS), "sha256": digest])
        return record.effectiveBefore.validated()
    }
    func timeUnchanged(_ entry: Entry, _ raw: [String: TimeEvidence]) -> Bool {
        valid(entry) && observedTimes(entry) == raw[entry.url.path]
    }
    func processGroup(_ group: [Entry], digest: String) throws {
        guard group.allSatisfy({ valid($0) }) else {
            try logger.emit("skip-group", ["reason": "member-changed"]); return
        }
        // Content identity is established independently of receipt chronology.
        // Same existing SHA-256 + byte comparison; no date can make unequal
        // content a duplicate or make identical content cease to be a duplicate.
        let representative = group[0]
        for entry in group.dropFirst() {
            guard try equalBytes(representative, entry) else {
                try logger.emit("skip-group", ["reason": "byte-mismatch-or-change"]); return
            }
        }
        try logger.emit("identical-content-group", ["sha256": digest, "members": group.map { $0.url.path }.joined(separator: " | ")])
        var raw = [String: TimeEvidence]()
        var effective = [String: TimeEvidence]()
        for entry in group {
            let observed = observedTimes(entry)
            raw[entry.url.path] = observed
            do {
                let chosen = try effectiveTimes(entry, raw: observed, digest: digest)
                effective[entry.url.path] = chosen
                try logger.emit("time-metadata", ["path": entry.url.path, "values": try encodedText(observed),
                                                 "effectiveValues": try encodedText(chosen), "sha256": digest])
            } catch {
                try logger.emit("skip-group", ["reason": "\(error)", "paths": group.map { $0.url.path }.joined(separator: " | ")]); return
            }
        }
        let decision = chooseGroupTime(group.map { effective[$0.url.path]! })
        guard let source = decision.source else {
            try logger.emit("skip-group", ["reason": decision.reason, "fallback": decision.fallback,
                                           "paths": group.map { $0.url.path }.joined(separator: " | ")]); return
        }
        let sorted = group.sorted { effective[$0.url.path]![source].ns! > effective[$1.url.path]![source].ns! }
        let keep = sorted[0]
        for entry in sorted {
            let field = effective[entry.url.path]![source]
            try logger.emit("time-selection", ["path": entry.url.path, "source": source.rawValue,
                                               "origin": field.origin, "selectedNS": String(field.ns!),
                                               "selectedTime": timeText(field.ns!), "fallback": decision.fallback])
        }
        groups += 1
        try logger.emit("duplicate-group", ["keep": keep.url.path, "timeBasis": source.rawValue, "fallback": decision.fallback,
                                           "sha256": digest, "members": sorted.map { $0.url.path }.joined(separator: " | ")])
        let destination = try normalizedDestination(keep, sorted)
        if let dst = destination {
            try logger.emit("normalization-evidence", ["from": keep.url.path, "originalGroupMember": dst.path, "sha256": digest])
        }
        // Freeze and re-read the SAME raw evidence before the first mutation.
        guard sorted.allSatisfy({ timeUnchanged($0, raw) }) else {
            try logger.emit("skip-group", ["reason": "time-metadata-changed-before-action"]); return
        }
        for old in sorted.dropFirst() {
            // Recompare immediately before each move: a keeper changing mid-group stops work.
            if !dry {
                guard try equalBytes(keep, old) else { throw Failure("Content changed before move") }
            }
            guard timeUnchanged(keep, raw), timeUnchanged(old, raw) else { throw Failure("File or time metadata changed before move") }
            try trash(old, reason: "byte-identical-duplicate")
        }
        if let dst = destination {
            guard timeUnchanged(keep, raw) else { throw Failure("Keeper or time metadata changed before rename") }
            if dry {
                // A path occupied by an exact duplicate is vacated by this plan only.
                if let current = try? snapshot(dst), !sorted.dropFirst().contains(where: { $0.url.path == dst.path && $0.state == current }) {
                    try logger.emit("skip-rename", ["path": keep.url.path, "reason": "destination-exists"])
                } else { try logger.emit("would-rename", ["from": keep.url.path, "to": dst.path]) }
            } else {
                let key = historyKey(keep.state)
                let previous = renameHistory[key]
                var record = RenameTimeRecord(beforePath: keep.url.path, afterPath: dst.path, beforeIdentity: keep.state,
                                              afterIdentity: nil, digest: digest, source: source.rawValue,
                                              selectedNS: effective[keep.url.path]![source].ns!,
                                              effectiveBefore: effective[keep.url.path]!, observedBefore: raw[keep.url.path]!,
                                              observedAfter: nil, phase: "pending")
                renameHistory[key] = record
                try saveHistory() // If this fails, rename is never attempted.
                if renamex_np(keep.url.path, dst.path, UInt32(RENAME_EXCL)) != 0 {
                    let code = errno
                    renameHistory[key] = previous
                    try saveHistory()
                    if code == EEXIST { try logger.emit("skip-rename", ["path": keep.url.path, "reason": "destination-exists"]) }
                    else { throw Failure("Exclusive rename failed: \(String(cString: strerror(code)))") }
                } else {
                    renamed += 1
                    let after = try snapshot(dst)
                    guard sameContentIdentity(keep.state, after) else { throw Failure("Identity changed after rename; pending journal retained") }
                    record.afterIdentity = after
                    let afterTimes = observedTimes(Entry(url: dst, state: after))
                    guard !TimeSource.allCases.contains(where: { ["failure", "invalid"].contains(afterTimes[$0].status) }) else {
                        throw Failure("Metadata unavailable after rename; pending journal retained")
                    }
                    record.observedAfter = afterTimes
                    record.phase = "complete"
                    renameHistory[key] = record
                    try saveHistory()
                    try logger.emit("renamed", ["from": keep.url.path, "to": dst.path, "source": source.rawValue,
                                                "selectedTime": timeText(record.selectedNS), "renameRecord": try encodedText(record)])
                }
            }
        }
    }
    func scheduledSlot() -> Double {
        let cal = Calendar.current
        let now = Date()
        let today = cal.date(bySettingHour: config.scheduleHour, minute: config.scheduleMinute, second: 0, of: now)!
        return (today <= now ? today : cal.date(byAdding: .day, value: -1, to: today)!).timeIntervalSince1970
    }
    func run() throws {
        guard try acquireLock() else { return }
        let mode = dry ? "dry-run" : "apply"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let fingerprint = SHA256.hash(data: try encoder.encode(config)).map { String(format: "%02x", $0) }.joined()
        let stampURL = stateDir.appendingPathComponent("schedule.json")
        let slot = scheduledSlot()
        if options.scheduled, let data = try? Data(contentsOf: stampURL),
           let stamp = try? JSONDecoder().decode(ScheduleState.self, from: data),
           stamp.slot >= slot, stamp.mode == mode, stamp.fingerprint == fingerprint {
            try logger.emit("skip-scheduled", ["reason": "slot-already-completed", "mode": mode]); return
        }
        try logger.emit("start", ["target": target.path, "mode": mode, "scheduled": String(options.scheduled), "timezone": TimeZone.current.identifier])
        resultNotifications = ResultNotifications(target: target, state: stateDir, mode: mode, scheduled: options.scheduled, slot: slot)
        if let fixtures = options.timeFixtures {
            timeFixtures = try JSONDecoder().decode([String: TimeEvidence].self, from: Data(contentsOf: fixtures))
        }
        let historyURL = stateDir.appendingPathComponent("rename-history.json")
        if fm.fileExists(atPath: historyURL.path) {
            // A corrupt journal is not an empty journal: abort without mutations.
            renameHistory = try JSONDecoder().decode([String: RenameTimeRecord].self, from: Data(contentsOf: historyURL))
        }
        let cacheURL = stateDir.appendingPathComponent("hash-cache.json")
        if let data = try? Data(contentsOf: cacheURL), let decoded = try? JSONDecoder().decode([String: CacheItem].self, from: data) { cache = decoded }
        let entries = try scan(target)
        let bySize = Dictionary(grouping: entries, by: { $0.state.size })
        let candidates = bySize.values.filter { $0.count > 1 }.flatMap { $0 }
        // A single shared wait, not one sleep per file. No daemon or file watcher.
        if (!candidates.isEmpty || config.cleanupOldInstallers) && config.recheckSeconds > 0 { Thread.sleep(forTimeInterval: config.recheckSeconds) }
        var touched = Set<String>()
        for size in bySize.keys.sorted() {
            guard let bucket = bySize[size], bucket.count > 1 else { continue }
            var byHash = [String: [Entry]]()
            for entry in bucket {
                do { byHash[try hash(entry), default: []].append(entry) }
                catch { touched.insert(entry.url.path); try logger.emit("error", ["path": entry.url.path, "reason": "\(error)"]) }
            }
            for digest in byHash.keys.sorted() {
                let group = byHash[digest]!
                guard group.count > 1 else { continue }
                group.forEach { touched.insert($0.url.path) }
                do { try processGroup(group, digest: digest) }
                catch { try logger.emit("error", ["reason": "\(error)", "group": digest]) }
            }
        }
        // Duplicate-group survivors are retained this run, even if old installers.
        if config.cleanupOldInstallers {
            for entry in entries where !touched.contains(entry.url.path) && ["dmg", "pkg"].contains(entry.url.pathExtension.lowercased()) {
                if Date().timeIntervalSince1970 - Double(entry.state.creation) / 1e9 >= config.installerRetentionDays * 86400 {
                    do { try trash(entry, reason: "old-installer") }
                    catch { try logger.emit("error", ["path": entry.url.path, "reason": "\(error)"]) }
                }
            }
        }
        // Retain only current, unchanged cache entries; trim removed/renamed files.
        nextCache = nextCache.filter { path, item in (try? snapshot(URL(fileURLWithPath: path))) == item.state }
        try JSONEncoder().encode(nextCache).write(to: cacheURL, options: .atomic)
        try logger.emit("summary", ["scanned": String(scanned), "eligible": String(entries.count), "hashed": String(hashed), "cacheHits": String(cacheHits), "comparedBytes": String(comparedBytes), "duplicateGroups": String(groups), "preservedGroups": String(logger.events.filter { $0["event"] == "skip-group" }.count), "trashed": String(trashed), "renamed": String(renamed), "errors": String(logger.errors), "mode": mode])
        if let report = options.report { try JSONSerialization.data(withJSONObject: logger.events, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]).write(to: report, options: .atomic) }
        if options.scheduled && logger.errors == 0 {
            try JSONEncoder().encode(ScheduleState(slot: slot, mode: mode, fingerprint: fingerprint)).write(to: stampURL, options: .atomic)
        }
        if logger.errors > 0 { throw Failure("Run completed with \(logger.errors) error(s); see log") }
    }
}
do {
    let cleaner = try Cleaner(Options())
    do {
        try cleaner.run()
        cleaner.resultNotifications?.finish(events: cleaner.logger.events, logger: cleaner.logger, sandbox: cleaner.options.sandbox != nil)
    }
    catch {
        try? cleaner.logger.emit("error", ["reason": "\(error)"])
        cleaner.resultNotifications?.finish(events: cleaner.logger.events, logger: cleaner.logger, sandbox: cleaner.options.sandbox != nil)
        throw error
    }
} catch {
    fputs("downloads-cleaner: \(error)\n", stderr)
    exit(1)
}
