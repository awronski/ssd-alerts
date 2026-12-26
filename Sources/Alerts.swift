import AppKit
import UserNotifications

enum IconState: Equatable {
    case normal, unavailable, warning

    static func resolve(warnings: [Warning], unavailable: Bool) -> IconState {
        if !warnings.isEmpty { return .warning }
        return unavailable ? .unavailable : .normal
    }

    // A non-template bitmap is necessary: menu bar template icons get retinted by macOS.
    func image() -> NSImage {
        let size = NSSize(width: 22, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            let color: NSColor = self == .warning ? .systemOrange : .black
            color.setStroke()
            color.setFill()
            let outline = NSBezierPath()
            outline.move(to: CGPoint(x: 1.5, y: 6))
            outline.line(to: CGPoint(x: 4.3, y: 14.3))
            outline.curve(to: CGPoint(x: 6.3, y: 16), controlPoint1: CGPoint(x: 4.6, y: 15.6),
                          controlPoint2: CGPoint(x: 5, y: 16))
            outline.line(to: CGPoint(x: 15.7, y: 16))
            outline.curve(to: CGPoint(x: 17.7, y: 14.3), controlPoint1: CGPoint(x: 17, y: 16),
                          controlPoint2: CGPoint(x: 17.4, y: 15.6))
            outline.line(to: CGPoint(x: 20.5, y: 6))
            outline.lineWidth = 1.7
            outline.stroke()
            let front = NSBezierPath(roundedRect: CGRect(x: 1.5, y: 1.8, width: 19, height: 6),
                                     xRadius: 2, yRadius: 2)
            front.lineWidth = 1.7
            front.stroke()
            NSBezierPath(ovalIn: CGRect(x: 15.4, y: 3.7, width: 2.2, height: 2.2)).fill()
            if self != .normal {
                let glyph = self == .warning ? "!" : "?"
                (glyph as NSString).draw(at: CGPoint(x: self == .warning ? 9.4 : 8.8, y: 7),
                                         withAttributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 8, weight: .black)])
            }
            return true
        }
        image.isTemplate = self != .warning
        return image
    }
}

enum Delivery {
    case accepted, pending, blocked, failed
}

final class Alerts: NSObject, UNUserNotificationCenterDelegate {
    var open: ((String, Period) -> Void)?
    var problem: ((String?) -> Void)?
    private let center = UNUserNotificationCenter.current()
    private var requesting = false

    func start() {
        center.delegate = self
        askPermission()
    }

    private func askPermission() {
        guard !requesting else { return }
        requesting = true
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.requesting = false
                self?.check(askIfNeeded: false)
            }
        }
    }

    static func blocked(_ authorization: UNAuthorizationStatus, _ alerts: UNNotificationSetting) -> Bool {
        authorization == .denied || (authorization != .notDetermined && alerts == .disabled)
    }

    static func message(_ status: UNAuthorizationStatus, _ setting: UNNotificationSetting) -> String? {
        if status == .notDetermined { return "Waiting for notification permission" }
        return blocked(status, setting) ? "Notifications off · Enable in System Settings" : nil
    }

    func check(askIfNeeded: Bool = true) {
        center.getNotificationSettings { [weak self] state in
            let status = state.authorizationStatus
            let message = Self.message(status, state.alertSetting)
            DispatchQueue.main.async {
                self?.problem?(message)
                if askIfNeeded && status == .notDetermined { self?.askPermission() }
            }
        }
    }

    static func request(_ warnings: [Warning]) -> UNNotificationRequest? {
        guard let first = warnings.first else { return nil }
        let content = UNMutableNotificationContent()
        content.title = "\(first.driveName) — Write limit exceeded"
        content.body = warnings.map { "\($0.period.title): \($0.detail)" }.joined(separator: "\n")
        content.sound = UNNotificationSound(named: UNNotificationSoundName("WriteAlert.wav"))
        content.userInfo = ["drive": first.driveID, "period": first.period.rawValue]
        return UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    }

    func send(_ warnings: [Warning], completion: @escaping (Delivery) -> Void) {
        guard let request = Self.request(warnings) else { return }
        center.getNotificationSettings { [weak self] settings in
            let status = settings.authorizationStatus
            if status == .notDetermined {
                DispatchQueue.main.async { completion(.pending) }
            } else if Self.blocked(status, settings.alertSetting) {
                DispatchQueue.main.async { completion(.blocked) }
            } else {
                self?.center.add(request) { error in
                    DispatchQueue.main.async { completion(error == nil ? .accepted : .failed) }
                }
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler reply: @escaping (UNNotificationPresentationOptions) -> Void) {
        reply([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler reply: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if let id = info["drive"] as? String, let raw = info["period"] as? Int, let period = Period(rawValue: raw) {
            DispatchQueue.main.async { self.open?(id, period) }
        }
        reply()
    }
}
