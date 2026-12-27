import AppKit
import SwiftUI

@main
@MainActor
final class SSDAlerts: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let monitor = Monitor()
    private let alerts = Alerts()
    private lazy var item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var icon: IconState?

    static func main() {
        let app = NSApplication.shared
        let delegate = SSDAlerts()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.target = self
        item.button?.action = #selector(toggle)
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        monitor.refreshIcon = { [weak self] in self?.refreshIcon() }
        monitor.notify = { [weak self] in self?.alerts.send($0, completion: $1) }
        alerts.problem = { [weak self] in self?.monitor.notificationProblem = $0 }
        alerts.open = { [weak self] id, period in
            self?.monitor.show(id, period: period)
            self?.present()
        }
        alerts.start()
        monitor.start()
    }

    private func refreshIcon() {
        let warnings = monitor.warnings
        let problem = monitor.drives.first { $0.automaticProblem != nil }
        let unavailable = problem != nil || monitor.drives.isEmpty || monitor.drives.contains { !$0.available }
        let next = IconState.resolve(warnings: warnings, unavailable: unavailable)
        if icon != next {
            icon = next
            item.button?.image = next.image()
        }
        let status = problem.map { "\($0.name) · \($0.automaticProblem?.message ?? "")" } ??
            (unavailable ? "Write counter unavailable" : "SSD Alerts")
        let message = warnings.isEmpty ? status :
            warnings.map { "\($0.driveName) · \($0.period.label) · \($0.detail)" }.joined(separator: "\n")
        item.button?.toolTip = message
        item.button?.setAccessibilityLabel(message)
    }

    @objc private func toggle() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            monitor.selectForPopover()
            present()
        }
    }

    private func present() {
        guard !popover.isShown, let button = item.button else { return }
        alerts.check()
        let controller = NSHostingController(rootView: Popover(monitor: monitor))
        controller.sizingOptions = [.preferredContentSize]
        popover.contentViewController = controller
        popover.contentSize = controller.view.fittingSize
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
        monitor.settings = false
        monitor.missingDrive = false
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor.stop()
    }
}
