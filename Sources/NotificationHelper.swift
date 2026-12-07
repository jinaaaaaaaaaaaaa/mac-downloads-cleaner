import AppKit
import UserNotifications

// Minimal LSUIElement app: no window, menu, Dock presence, or resident service.
final class NotificationDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let center = UNUserNotificationCenter.current()
    let args = CommandLine.arguments
    var receipt: URL? {
        guard let i = args.firstIndex(of: "--receipt"), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }
    func end(_ values: [String: Any]) {
        if let url = receipt, let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]) {
            try? data.write(to: url, options: .atomic)
        }
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }
    func applicationDidFinishLaunching(_ note: Notification) {
        center.delegate = self
        if args.contains("--authorize") {
            center.requestAuthorization(options: [.alert]) { granted, error in
                self.end(["status": granted ? "authorized" : "denied", "error": error?.localizedDescription ?? ""])
            }
        } else if let i = args.firstIndex(of: "--send"), i + 1 < args.count {
            send(URL(fileURLWithPath: args[i + 1]))
        } else if args.contains("--status") {
            center.getNotificationSettings { s in self.end(self.settings(s)) }
        } else {
            // Notification response callbacks are delivered shortly after launch.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { NSApp.terminate(nil) }
        }
    }
    func settings(_ s: UNNotificationSettings) -> [String: Any] {
        ["authorization": s.authorizationStatus.rawValue, "alertStyle": s.alertStyle.rawValue,
         "alertSetting": s.alertSetting.rawValue, "soundSetting": s.soundSetting.rawValue,
         "notificationCenterSetting": s.notificationCenterSetting.rawValue]
    }
    func send(_ url: URL) {
        do {
            let data = try Data(contentsOf: url)
            guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = result["id"] as? String, let title = result["notificationTitle"] as? String,
                  let body = result["notificationBody"] as? String else { throw NSError(domain: "Invalid result payload", code: 1) }
            center.getNotificationSettings { s in
                guard s.authorizationStatus == .authorized || s.authorizationStatus == .provisional else {
                    var info = self.settings(s); info["status"] = "not-authorized"; self.end(info); return
                }
                let content = UNMutableNotificationContent()
                content.title = title; content.body = body; content.sound = nil
                content.userInfo = ["report": url.path]
                let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
                self.center.add(request) { error in
                    var info = self.settings(s)
                    info["status"] = error == nil ? "accepted-by-macOS" : "delivery-failed"
                    info["error"] = error?.localizedDescription ?? ""
                    // Acceptance does not imply visibility: Focus/preview settings may suppress it.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.end(info) }
                }
            }
        } catch { end(["status": "payload-error", "error": error.localizedDescription]) }
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
        completion([.banner, .list])
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completion: @escaping () -> Void) {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let path = response.notification.request.content.userInfo["report"] as? String {
            let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
            let allowed = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/DownloadsCleaner/state/results").path + "/"
            if url.path.hasPrefix(allowed), url.pathExtension == "json" { NSWorkspace.shared.open(url) }
        }
        completion(); DispatchQueue.main.asyncAfter(deadline: .now() + 1) { NSApp.terminate(nil) }
    }
}
let app = NSApplication.shared
let delegate = NotificationDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
