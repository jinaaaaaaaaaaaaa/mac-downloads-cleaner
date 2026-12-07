import Foundation
import CryptoKit
import Darwin

// Observation and delivery only. No decisions about cleanup eligibility/order.
struct MovedResult: Codable {
    let path: String
    let destination: String
    let reason: String
    let bytes: Int64
    let identity: String
}
struct CleanupResult: Codable {
    var id: String
    var started: Date
    var completed: Date
    var mode: String
    var scheduled: Bool
    var scope = "Downloads 최상위 일반 파일의 논리적 크기 합계(숨김 파일 포함). 하위 폴더·심볼릭 링크 제외. SSD 여유 공간 증가량이 아님."
    var beforeBytes: Int64?
    var afterBytes: Int64?
    var diskBytes: Int64?
    var moved: [MovedResult]
    var errors: [String]
    var measurementErrors: [String]
    var renamed: [[String: String]]
    var title: String {
        if !errors.isEmpty { return "Downloads 정리 · 일부 파일 처리 실패" }
        return moved.isEmpty && renamed.isEmpty ? "Downloads 검사 완료" : "Downloads 정리 완료"
    }
    var movedBytes: Int64 { moved.reduce(0) { $0 + $1.bytes } }
    var duplicates: Int { moved.filter { $0.reason == "byte-identical-duplicate" }.count }
    var installers: Int { moved.filter { $0.reason == "old-installer" }.count }
    static func size(_ bytes: Int64?) -> String {
        guard let bytes = bytes else { return "측정 불가" }
        let n = Double(bytes)
        if n >= 1_000_000_000 { return String(format: "%.1fGB", n / 1_000_000_000) }
        if n >= 1_000_000 { return String(format: "%.1fMB", n / 1_000_000) }
        if n >= 1000 { return String(format: "%.1fKB", n / 1000) }
        return "\(bytes)B"
    }
    var body: String {
        if errors.isEmpty && moved.isEmpty && renamed.isEmpty { return "정리할 파일 없음" }
        var lines = ["Downloads(최상위 파일): \(Self.size(beforeBytes)) → \(Self.size(afterBytes))",
                     "중복 \(duplicates)개 · 설치파일 \(installers)개",
                     "\(Self.size(movedBytes)) 휴지통으로 이동"]
        if !errors.isEmpty { lines.append("일부 파일 처리 실패 \(errors.count)건 · \(String(errors[0].prefix(90)))") }
        if !renamed.isEmpty { lines.append("이름 정리 \(renamed.count)개") }
        if let disk = diskBytes { lines.append("전체 SSD: \(Self.size(disk))") }
        let names = moved.prefix(2).map { String(URL(fileURLWithPath: $0.path).lastPathComponent.prefix(70)) }
        if !names.isEmpty { lines.append(names.joined(separator: ", ") + (moved.count > 2 ? " 외 \(moved.count - 2)개" : "")) }
        return lines.joined(separator: "\n")
    }
}

final class ResultNotifications {
    let target: URL, state: URL, mode: String, scheduled: Bool
    let started = Date()
    let slot: Double
    var before: Int64?
    var measurementErrors = [String]()
    var moved = [MovedResult]()
    var identities = Set<String>()
    var finished = false
    init(target: URL, state: URL, mode: String, scheduled: Bool, slot: Double) {
        self.target = target; self.state = state; self.mode = mode; self.scheduled = scheduled; self.slot = slot
        before = measure()
    }
    func measure() -> Int64? {
        do {
            var total: Int64 = 0
            for url in try FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil) {
                let s = try snapshot(url)
                if s.mode & UInt16(S_IFMT) == UInt16(S_IFREG) { total += s.size }
            }
            return total
        } catch { measurementErrors.append("Downloads size: \(error)"); return nil }
    }
    func record(_ entry: Entry, reason: String, destination: String) {
        let key = "\(entry.state.device):\(entry.state.inode)"
        guard identities.insert(key).inserted else { return }
        moved.append(MovedResult(path: entry.url.path, destination: destination, reason: reason,
                                 bytes: entry.state.size, identity: key))
    }
    // Bounded subprocess. Disk and notification failures never escape into cleanup.
    static func process(_ executable: String, _ args: [String], timeout: Double = 8) throws -> Data {
        let p = Process(); let out = Pipe()
        p.executableURL = URL(fileURLWithPath: executable); p.arguments = args
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.03) }
        if p.isRunning { p.terminate(); throw Failure("Helper timeout: \(executable)") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        guard p.terminationStatus == 0 else { throw Failure("Helper exit \(p.terminationStatus): \(executable)") }
        return data
    }
    static func ssdCapacity() throws -> Int64 {
        func info(_ name: String) throws -> [String: Any] {
            let d = try process("/usr/sbin/diskutil", ["info", "-plist", name])
            guard let v = try PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] else { throw Failure("Invalid disk info") }
            return v
        }
        let boot = try info("/System/Volumes/Data")
        guard let stores = boot["APFSPhysicalStores"] as? [[String: Any]] else { throw Failure("Physical SSD mapping unavailable") }
        var disks = Set<String>(); var total: Int64 = 0
        for store in stores {
            guard let partition = store["APFSPhysicalStore"] as? String,
                  partition.range(of: "^disk[0-9]+s[0-9]+$", options: .regularExpression) != nil else { throw Failure("Unknown physical store") }
            let disk = partition.replacingOccurrences(of: "s[0-9]+$", with: "", options: .regularExpression)
            if disks.insert(disk).inserted {
                let v = try info(disk)
                guard v["WholeDisk"] as? Bool == true, v["SolidState"] as? Bool == true,
                      v["Internal"] as? Bool == true, let size = v["TotalSize"] as? NSNumber else { throw Failure("Internal physical SSD not identified") }
                total += size.int64Value
            }
        }
        guard total > 0 else { throw Failure("Physical SSD capacity unavailable") }
        return total
    }
    func finish(events: [[String: String]], logger: Logger, sandbox: Bool) {
        guard !finished else { return }; finished = true
        do {
            let after = measure()
            var disk: Int64?
            if !sandbox { do { disk = try Self.ssdCapacity() } catch { measurementErrors.append("SSD capacity: \(error)") } }
            var errors = events.filter { $0["event"] == "error" }.map { $0["reason"] ?? "Unknown error" }
            if errors.count > 1 { errors.removeAll { $0.hasPrefix("Run completed with ") } }
            let resultID = scheduled ? "daily-\(Int(slot))" : "manual-\(UUID().uuidString)"
            // Separate success/partial delivery keys: retries of the same daily
            // partial result are suppressed without suppressing later success.
            let status = errors.isEmpty ? "success" : "partial"
            let id = resultID + "-" + status
            let result = CleanupResult(id: id, started: started, completed: Date(), mode: mode, scheduled: scheduled,
                                       beforeBytes: before, afterBytes: after, diskBytes: disk, moved: moved,
                                       errors: errors, measurementErrors: measurementErrors,
                                       renamed: events.filter { $0["event"] == "renamed" })
            let reports = state.appendingPathComponent("results")
            try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // Preserve each attempt even when its notification is deduplicated.
            let report = reports.appendingPathComponent(id + "-" + UUID().uuidString + ".json")
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
            var payload = try JSONSerialization.jsonObject(with: enc.encode(result)) as! [String: Any]
            payload["notificationTitle"] = result.title
            payload["notificationBody"] = result.body
            try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]).write(to: report, options: .atomic)
            try? logger.emit("result-report", ["path": report.path, "id": id, "beforeBytes": before.map(String.init) ?? "unknown",
                                             "afterBytes": after.map(String.init) ?? "unknown", "movedBytes": String(result.movedBytes),
                                             "duplicates": String(result.duplicates), "installers": String(result.installers),
                                             "measurementErrors": measurementErrors.joined(separator: " | ")])
            guard mode == "apply", !sandbox else { return }
            // At-most-once attempt journal is independent from schedule.json.
            // Persist before delivery: a crash cannot cause repeated alerts.
            let journal = state.appendingPathComponent("notification-attempts.json")
            var attempts = [String: String]()
            if FileManager.default.fileExists(atPath: journal.path) {
                attempts = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: journal))
            }
            guard attempts[id] == nil else {
                try? logger.emit("notification-status", ["id": id, "status": "duplicate-suppressed"]); return
            }
            attempts[id] = ISO8601DateFormatter().string(from: Date())
            // Keep 400 most recent attempts; the daily cleanup stamp remains authoritative.
            let keys = attempts.keys.sorted { attempts[$0]! > attempts[$1]! }.prefix(400)
            attempts = Dictionary(uniqueKeysWithValues: keys.map { ($0, attempts[$0]!) })
            try enc.encode(attempts).write(to: journal, options: .atomic)
            let app = state.deletingLastPathComponent().appendingPathComponent("Downloads Cleaner Notifications.app")
            guard FileManager.default.fileExists(atPath: app.path) else { throw Failure("Notification helper not installed") }
            let receipt = reports.appendingPathComponent(id + "-delivery.json")
            _ = try Self.process("/usr/bin/open", ["-W", "-g", app.path, "--args", "--send", report.path, "--receipt", receipt.path], timeout: 18)
            let reply = try Data(contentsOf: receipt)
            try? logger.emit("notification-status", ["id": id, "receipt": String(decoding: reply, as: UTF8.self)])
        } catch {
            try? logger.emit("notification-error", ["reason": "\(error)"])
        }
    }
}
