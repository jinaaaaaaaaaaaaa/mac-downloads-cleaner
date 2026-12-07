// Standalone unit harness for result delivery failure and retry deduplication.
// Compiled with ResultNotifications.swift, never with production main.swift.
import Foundation
import Darwin
struct Failure: Error { let message: String; init(_ s: String) { message = s } }
struct Snapshot { let device: Int32; let inode: UInt64; let mode: UInt16; let size: Int64 }
struct Entry { let url: URL; let state: Snapshot }
func snapshot(_ url: URL) throws -> Snapshot {
    var s = stat()
    guard lstat(url.path, &s) == 0 else { throw Failure("lstat") }
    return Snapshot(device: s.st_dev, inode: s.st_ino, mode: s.st_mode, size: s.st_size)
}
final class Logger {
    var events = [[String: String]]()
    func emit(_ kind: String, _ details: [String: String] = [:]) throws {
        var e = details; e["event"] = kind; events.append(e)
    }
}
let fm = FileManager.default
let root = URL(fileURLWithPath: "/private/tmp/notification-result-unit-" + UUID().uuidString)
try fm.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: root) }
let target = root.appendingPathComponent("Downloads")
let state = root.appendingPathComponent("state")
try fm.createDirectory(at: target, withIntermediateDirectories: true)
try fm.createDirectory(at: state, withIntermediateDirectories: true)
let file = target.appendingPathComponent("sample.pdf")
try Data("abc".utf8).write(to: file)
let entry = Entry(url: file, state: try snapshot(file))
let log = Logger()
let slot = 1234567890.0
func run(_ errors: [[String: String]]) {
    let stats = ResultNotifications(target: target, state: state, mode: "apply", scheduled: true, slot: slot)
    stats.record(entry, reason: "byte-identical-duplicate", destination: "isolated-unit-trash")
    stats.record(entry, reason: "byte-identical-duplicate", destination: "isolated-unit-trash")
    assert(stats.moved.count == 1)
    stats.finish(events: errors, logger: log, sandbox: false) // missing helper: never sends an alert
}
let failure = [["event": "error", "reason": "simulated processing failure"]]
run(failure)
assert(log.events.last?["event"] == "notification-error")
run(failure)
assert(log.events.last?["status"] == "duplicate-suppressed")
run([]) // later successful retry uses a distinct result status
assert(log.events.last?["event"] == "notification-error")
run([])
assert(log.events.last?["status"] == "duplicate-suppressed")
let journal = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: state.appendingPathComponent("notification-attempts.json")))
assert(journal.count == 2)
let reports = try fm.contentsOfDirectory(at: state.appendingPathComponent("results"), includingPropertiesForKeys: nil)
assert(reports.count == 4) // preserve every attempt independently of alerts
for url in reports {
    let r = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    assert((r["moved"] as! [[String: Any]]).count == 1)
    if !(r["errors"] as! [String]).isEmpty {
        assert((r["notificationTitle"] as! String).contains("일부 파일 처리 실패"))
    }
}
print("PASS: identity dedup; delivery failure isolated; repeated partial/success suppressed; reports preserved")
