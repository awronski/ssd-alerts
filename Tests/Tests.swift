import AppKit
import Foundation
import SwiftUI
import UserNotifications

private let gb: UInt64 = 1_000_000_000

private extension History {
    // Ordinary fixtures simulate synchronous acceptance by Notification Center.
    mutating func crossings(_ limits: Limits) -> [Period] {
        let periods = due(limits)
        for period in periods { delivered(period) }
        return periods
    }
}

private func reading(_ time: Int, _ value: UInt64, source: String = "a") -> Reading {
    Reading(source: source, time: time, counter: value * gb)
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String,
                    file: StaticString = #fileID, line: UInt = #line) {
    if !condition() {
        print("FAIL: \(file):\(line): \(message)")
        exit(1)
    }
}

@main
enum Tests {
    @MainActor
    static func main() throws {
        if CommandLine.arguments.last == "probe" {
            guard let devices = Drive.discover(), !devices.isEmpty else {
                print("No supported drives discovered")
                exit(1)
            }
            var conflicts = Set<String>()
            let drives = Drive.resolve(devices, conflicts: &conflicts)
            let observer = DriveObserver {}
            expect(observer != nil, "Disk Arbitration unavailable")
            expect(Set(drives.map(\.id)).count == drives.count, "Duplicate drive keys")
            let repeated = Drive.resolve(Drive.discover() ?? [], conflicts: &conflicts)
            expect(repeated.map(\.id) == drives.map(\.id), "Changing keys during re-scan")
            for drive in drives {
                guard let first = drive.read(), let second = drive.read(), second >= first else {
                    print("Write counter unavailable or decreasing")
                    exit(1)
                }
            }
            print("Readable physical drives: \(drives.count); durable keys: \(drives.filter(\.persistent).count)")
            return
        }
        try history()
        gapsAndClockChanges()
        try sleepAndRecovery()
        try monitorLifecycle()
        try notificationRecovery()
        try sleepAndRetry()
        try collisionRecovery()
        editor()
        try notificationAndIcon()
        try fullWeek()
        expect(!Drive.supported(bus: "Virtual Interface", location: "File", medium: "Solid State"), "Disk image")
        expect(!Drive.supported(bus: "SATA", location: "Internal", medium: "Rotational"), "Rotational drive")
        expect(Drive.supported(bus: "USB", location: "External", medium: ""), "Unknown USB media")
        print("Passed: limits, locales, gaps, clocks, idle persistence, drive identity, retries, icons and charts")
    }

    static func history() throws {
        var a = History(), b = History()
        let limits: Limits = [.minute: 5, .fiveMinutes: 9, .day: 10]
        a.record(reading(0, 1000))
        b.record(reading(0, 3000, source: "b"))
        expect(a.total(.week) == 0 && a.crossings(limits).isEmpty, "Initial counter is a baseline")
        a.record(reading(30, 1005))
        expect(a.crossings(limits).isEmpty, "Exactly at limit")
        a.record(reading(60, 1011))
        expect(a.crossings(limits) == [.minute, .fiveMinutes, .day], "Independent simultaneous crossings")
        expect(a.crossings(limits).isEmpty, "Deduplicate")
        b.record(reading(60, 3001, source: "b"))
        expect(b.exceeded(limits).isEmpty && b.total(.day) == gb, "Isolation")
        a.record(reading(90, 1011))
        expect(a.total(.minute) == 6 * gb && a.total(.hour) == 11 * gb, "Sliding cutoff")
        a.record(reading(120, 1011))
        expect(a.crossings(limits).isEmpty && !a.silenced.contains(.minute), "Rearm")
        a.record(reading(150, 1017))
        expect(a.crossings(limits) == [.minute], "Second incident")
        a.updateLimits(from: limits, to: [.minute: 7])
        expect(a.crossings([.minute: 7]).isEmpty && a.silenced.isEmpty, "Editing and disabling rules")
        a.record(reading(180, 1018))
        expect(a.crossings([:]).isEmpty, "No rules")
        var edge = History()
        edge.record(reading(0, 1))
        edge.record(reading(30, 3))
        edge.record(reading(60, 22))
        expect(edge.crossings([.minute: 20]) == [.minute], "First crossing")
        edge.record(reading(90, 22))
        expect(edge.exceeded([.minute: 20]).isEmpty && edge.crossings([.minute: 20]).isEmpty, "No longer exceeded")
        edge.record(reading(100, 24))
        expect(edge.crossings([.minute: 20]).isEmpty, "Don't spam near the limit")

        var jitter = History()
        for (i, time) in [0, 30, 60, 89].enumerated() {
            jitter.record(reading(time, UInt64(i)))
        }
        expect(jitter.total(.minute) == 2 * gb && jitter.crossings([.minute: 2.5]).isEmpty,
               "One second of timer jitter must not turn a minute into 89 seconds")
        expect(jitter.buckets(.hour).last?.bytes == 2 * gb, "Same cutoff in chart and alert")
        jitter.record(reading(160, 99))
        expect(jitter.total(.minute) == 0 && jitter.isPartial(.minute), "Missed tick is not a one-minute burst")
    }

    static func gapsAndClockChanges() {
        var h = History()
        h.record(reading(0, 0))
        h.record(reading(120, 20))
        h.record(reading(150, 21))
        expect(h.total(.hour) == 21 * gb, "Keep the aggregate across a gap")
        expect(!h.buckets(.hour).last!.known, "A later write must not fill a hole in the same bin")
        h.record(reading(180, 22))
        expect(h.buckets(.hour).last!.known, "Full coverage resumes at a clean boundary")
        expect(h.crossings([.hour: 10]) == [.hour], "Initial warning")
        h.record(reading(179, 23))
        expect(h.total(.hour) == 23 * gb && h.crossings([.hour: 10]).isEmpty,
               "Small clock steps preserve writes and notification state")
        h.record(reading(1200, 30))
        h.record(reading(600, 32))
        expect(h.total(.hour) == 23 * gb && h.isPartial(.hour), "Only future history is invalidated")
        h.record(reading(630, 34))
        expect(h.total(.minute) == 2 * gb, "No fabricated jump from a reset baseline")

        var reset = History()
        reset.record(reading(0, 0))
        reset.record(reading(60, 0))
        reset.record(reading(90, 10, source: "other"))
        reset.record(reading(120, 11, source: "other"))
        let bins = reset.buckets(.hour)
        expect(bins[58].known && !bins[59].known, "Keep observed zero bins; do not mask a reset")
        var initial = History()
        initial.record(reading(30, 0))
        initial.record(reading(60, 1))
        expect(!initial.buckets(.hour).last!.known, "First partial bucket isn't complete")

        var correction = History()
        for t in stride(from: 0, through: 7200, by: 30) {
            correction.record(reading(t, UInt64(t / 30)))
        }
        correction.record(reading(7190, 241))
        let hour = correction.buckets(.hour)
        expect(hour.dropLast().allSatisfy(\.known) && !hour.last!.known,
               "Rollback must not grey out valid chart coverage")
        correction.record(reading(7100, 242))
        expect(correction.buckets(.hour).filter(\.known).count == 59,
               "A second rollback trims rather than drops archived coverage")
    }

    static func sleepAndRecovery() throws {
        var h = History()
        h.record(reading(0, 100))
        h.record(reading(7200, 125))
        expect(h.total(.hour) == 0 && h.total(.day) == 25 * gb, "Don't compress a long gap into a burst")
        expect(h.isPartial(.hour) && !h.buckets(.hour).contains(where: \.known), "Unknown distribution")
        h.record(reading(7230, 127))
        expect(h.total(.minute) == 2 * gb, "Resume")
        h.record(reading(7260, 4))
        h.record(reading(7290, 500, source: "new"))
        expect(h.total(.day) == 27 * gb, "Counter reset or replacement never creates a spike")
        expect(h.crossings([.day: 20]) == [.day], "History preserved")

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = Storage(folder: folder)
        try disk.save(h, for: "test")
        var restored = try disk.load("test")
        expect(restored.total(.day) == 27 * gb && restored.crossings([.day: 20]).isEmpty, "Restart deduplication")
        restored.record(reading(7320, 501, source: "new"))
        expect(restored.total(.day) == 28 * gb, "Resume same driver")
        restored.record(reading(7000, 600, source: "new"))
        expect(restored.total(.day) == 0, "Backwards clock")
        restored.record(reading(7000 + Period.week.rawValue + 1, 601, source: "new"))
        expect(restored.total(.week) == 0, "Old writes expire")
    }

    @MainActor
    static func notificationAndIcon() throws {
        let warnings = [Warning(driveID: "test", driveName: "Test Drive", period: .hour, written: 51, limit: 50)]
        let request = Alerts.request(warnings)
        expect(request?.content.title.contains("Test Drive") == true, "Notification names correct drive")
        expect(request?.content.body.contains("51 of 50 GB") == true, "Notification includes total and limit")
        expect(request?.trigger == nil && request?.content.sound != nil, "Immediate audible notification")
        let chime = UNNotificationSound(named: UNNotificationSoundName("WriteAlert.wav"))
        expect(request?.content.sound == chime, "Use the SSD write alert chime, not the system default")
        let url = URL(fileURLWithPath: "Resources/WriteAlert.wav")
        let duration = NSSound(contentsOf: url, byReference: false)?.duration ?? 0
        expect(duration > 0 && duration < 2, "The alert must be a playable, short sound")
        expect(request?.content.userInfo["period"] as? Int == 3600, "Click routes to the right period")
        expect(Alerts.request([]) == nil, "No empty notifications")
        expect(IconState.resolve(warnings: warnings, unavailable: true) == .warning, "Warning has priority")
        expect(IconState.resolve(warnings: [], unavailable: false) == .normal, "Normal after recovery")
        expect(IconState.normal.image().isTemplate && !IconState.warning.image().isTemplate, "Preserve warning tint")
        let bitmap = NSBitmapImageRep(data: IconState.warning.image().tiffRepresentation!)!
        var orange = 0
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh {
                if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   c.alphaComponent > 0.5 && c.redComponent > 0.8 && c.greenComponent > 0.25 && c.blueComponent < 0.35 {
                    orange += 1
                }
            }
        }
        expect(orange > 10, "Actual orange pixels, not a monochrome glyph")
    }

    static func fullWeek() throws {
        var h = History()
        let week = Period.week.rawValue
        for i in 0...(week / 30 + 2) {
            h.record(Reading(source: "one", time: i * 30, counter: UInt64(i) * 1000))
        }
        for (period, count) in [(Period.hour, 60), (.day, 24), (.week, 7)] {
            let bins = h.buckets(period)
            expect(!h.isPartial(period) && bins.count == count, "Complete period with expected bar count")
            expect(bins.allSatisfy { $0.known && $0.bytes == UInt64(period.rawValue / 30 / count) * 1000 },
                   "Correct write volume in every bin")
            expect(h.total(period) == bins.reduce(0) { $0 + $1.bytes }, "Chart and rolling total agree")
        }
    }
}

private extension Tests {
    static func editor() {
        for input in ["5.125", " 5,125 ", "٥٫١٢٥", "۵٫۱۲۵", "５.１２５"] {
            expect(parseLimit(input) == 5.125, "Localized decimal: \(input)")
        }
        for locale in ["ar_EG", "fa_IR", "pl_PL", "en_US"] {
            let text = 1200.123.formatted(.number.locale(Locale(identifier: locale))
                .grouping(.never).precision(.fractionLength(0...3)))
            expect(parseLimit(text) == 1200.123, "Editor round trip: \(locale)")
        }
        for input in ["", "-1", "0", "0.0001", "1.1200", "1e9", "nan", "inf", "1,2.3", "1 000"] {
            expect(parseLimit(input) == nil, "Reject invalid number: \(input)")
        }
    }

    static func fixture(_ name: String = "first", read: @escaping () -> UInt64?) -> Drive {
        Drive(stableID: "test", source: name, name: "External", bsd: name, isInternal: false, read: read)
    }

    @MainActor
    static func monitorLifecycle() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let storage = Storage(folder: folder, preferences: nil)
        let monitor = Monitor(storage: storage)
        var counter: UInt64? = 0
        let disk = fixture { counter }
        monitor.rescan([disk])
        monitor.sample(at: 0)
        expect(monitor.protectingShortRules, "Protect short polls against App Nap")
        monitor.flush()
        monitor.sample(at: 14400)
        let idle = try storage.load("test")
        expect(idle.last?.time == 0, "Do not write idle checkpoints on the periodic tick")
        monitor.stop()
        expect(!monitor.protectingShortRules, "Release activity on exit")
        let saved = try storage.load("test")
        expect(saved.last?.time == 14400, "Flush the last idle baseline on exit")

        let next = Monitor(storage: storage)
        next.rescan([disk])
        var received: [Period] = []
        next.notify = { warnings, reply in received += warnings.map(\.period); reply(.accepted) }
        counter = 6 * gb
        next.sample(at: 14420)
        expect(received == [.minute], "Brief restart after hours idle must not hide a real burst")
        counter = nil
        next.sample(at: 14430)
        expect(next.warnings.isEmpty && !next.protectingShortRules, "Stale readings are not active alarms")
        counter = 6 * gb
        next.drives[0].limits = [.day: 100]
        next.sample(at: 14440)
        expect(!next.protectingShortRules, "No power assertion with only long rules")
        next.drives[0].limits = [.fiveMinutes: 100]
        next.sample(at: 14450)
        expect(next.protectingShortRules, "Five-minute rule needs timely readings too")
        next.stop()
    }

    @MainActor
    static func notificationRecovery() throws {
        expect(!Alerts.blocked(.notDetermined, .disabled), "Do not tell users to change settings while asking")
        expect(Alerts.blocked(.denied, .enabled) && Alerts.blocked(.authorized, .disabled), "Blocked alerts")
        expect(!Alerts.blocked(.authorized, .enabled), "Allowed alerts")
        expect(Alerts.message(.notDetermined, .disabled)?.contains("Waiting") == true,
               "Explain unanswered permissions without suggesting Settings")
        expect(Alerts.message(.denied, .disabled)?.contains("Settings") == true &&
               Alerts.message(.authorized, .enabled) == nil, "Explain denied, not authorized notifications")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let storage = Storage(folder: folder, preferences: nil)
        let monitor = Monitor(storage: storage)
        var bytes: UInt64 = 0
        let disk = fixture { bytes }
        var replies: [(Delivery) -> Void] = []
        var batches: [[Period]] = []
        monitor.notify = { warnings, reply in
            batches.append(warnings.map(\.period))
            replies.append(reply)
        }
        monitor.rescan([disk])
        let drive = monitor.drives[0]
        drive.limits = [.hour: 5, .day: 8]
        monitor.sample(at: 0)
        bytes = 10 * gb
        monitor.sample(at: 30)
        monitor.sample(at: 40)
        expect(batches == [[.hour, .day]], "One grouped attempt while awaiting delivery")
        monitor.flush()
        let before = try storage.load("test")
        expect(before.silenced.isEmpty, "In-flight requests must not suppress alerts on restart")
        replies[0](.pending)
        monitor.sample(at: 60)
        expect(replies.count == 2, "Try again after permission resolves")
        replies[1](.failed)
        monitor.sample(at: 65)
        expect(replies.count == 2 && drive.retry.count == 2, "Rate limit on early extra polls")
        monitor.sample(at: 90)
        expect(replies.count == 3, "Retry transient failures on an ordinary poll")
        replies[2](.accepted)
        monitor.sample(at: 120)
        monitor.flush()
        let accepted = try storage.load("test")
        expect(accepted.silenced == [.hour, .day] && replies.count == 3, "Persist only accepted warnings")
        monitor.sample(at: 86500)
        bytes = 20 * gb
        monitor.sample(at: 86530)
        expect(replies.count == 4, "Rearm when previous incident expires")
        replies[3](.blocked)
        monitor.sample(at: 86560)
        expect(replies.count == 4, "No request storm while denied")
        monitor.sample(at: 86830)
        expect(replies.count == 5, "Retry when permission could have changed")
        monitor.sample(at: 180000)
        bytes = 30 * gb
        monitor.sample(at: 180030)
        expect(replies.count == 6, "A new incident supersedes an old pending request")
        replies[4](.accepted)
        expect(drive.history.silenced.isEmpty, "Late completion cannot mute the next incident")
        replies[5](.failed)
        monitor.sample(at: 270000)
        expect(replies.count == 6 && drive.retry.isEmpty, "Do not retry a resolved incident")
        monitor.stop()
    }

    @MainActor
    static func sleepAndRetry() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let monitor = Monitor(storage: Storage(folder: folder, preferences: nil))
        var bytes: UInt64 = 0
        monitor.rescan([fixture { bytes }])
        var batches: [[Period]] = []
        monitor.notify = { warnings, reply in
            batches.append(warnings.map(\.period))
            reply(batches.count == 2 ? .failed : .accepted)
        }
        monitor.sample(at: 0)
        monitor.sample(at: 30)
        bytes = 40 * gb
        monitor.prepareForSleep(at: 50)
        monitor.sample(at: 4000)
        expect(batches == [[.minute, .fiveMinutes]], "Catch a burst between the last poll and sleep")
        monitor.drives[0].limits = [.minute: 5]
        bytes += 6 * gb
        monitor.sample(at: 4030)
        monitor.sample(at: 4059)
        expect(batches.count == 3 && batches.last == [.minute], "Retry even if next poll is one second early")
        monitor.sample(at: 4089)
        expect(batches.count == 3, "No late retry or duplicate after recovery")
        let previous = monitor.selection
        monitor.show("gone", period: .week)
        expect(monitor.selection == previous && monitor.missingDrive && monitor.period == .day,
               "Stale notification must not open another drive's chart")
        monitor.show("test", period: .hour)
        expect(!monitor.missingDrive && monitor.period == .hour, "Clear missing-drive warning on valid navigation")
        monitor.stop()
    }

    @MainActor
    static func collisionRecovery() throws {
        for value in [nil, "", "   ", "0000-0000", "00000000-0000-0000-0000-000000000000", "---"] as [String?] {
            expect(Drive.identifier(uuid: value, serial: " good ") == "good", "Fallback to valid serial")
            expect(Drive.identifier(uuid: value, serial: "000-000") == nil, "Ignore placeholder IDs")
        }
        expect(Drive.identifier(uuid: " media ", serial: "other") == "media", "Prefer a media identifier")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let monitor = Monitor(storage: Storage(folder: folder, preferences: nil))
        var bytes: UInt64 = 0
        let first = fixture { bytes }
        let second = fixture("second") { 90 * gb }
        monitor.rescan([first])
        let original = monitor.drives[0]
        original.limits = [.hour: 42]
        monitor.sample(at: 0)
        bytes = 3 * gb
        monitor.sample(at: 30)
        monitor.rescan([second, first])
        monitor.sample(at: 60)
        expect(monitor.selected === original && monitor.drives.allSatisfy { !$0.device.persistent },
               "Collision keeps live selection and demotes both keys")
        expect(original.history.total(.hour) == 3 * gb && original.limits == [.hour: 42],
               "Keep live limits and counters during collision")
        expect(monitor.drives[0].history.total(.hour) == 0 && monitor.drives[0].limits == defaultLimits,
               "Never transfer readings or limits to the other drive")
        monitor.rescan([second])
        expect(!monitor.drives[0].device.persistent, "Unplugging one device does not restore an ambiguous ID")
        monitor.rescan([])
        monitor.rescan([first])
        expect(monitor.drives[0].id == "first", "Known collision remains connection-only on reconnect")
        monitor.stop()
    }
}
