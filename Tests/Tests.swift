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
            var smart = 0
            for drive in drives {
                guard let first = drive.read(), let second = drive.read(), second >= first else {
                    print("Write counter unavailable or decreasing")
                    exit(1)
                }
                if let readWear = drive.readWear {
                    guard let first = readWear(), let second = readWear(), second.units >= first.units else {
                        print("NVMe SMART advertised but repeated reads failed or writes decreased")
                        exit(1)
                    }
                    smart += 1
                }
            }
            print("Readable physical drives: \(drives.count); durable keys: \(drives.filter(\.persistent).count)")
            print(smart == 0 ? "No SMART-capable drives found; wear access unverified." :
                  "Two successful SMART reads on \(smart) drive(s).")
            return
        }
        try history()
        gapsAndClockChanges()
        try sleepAndRecovery()
        monitoringStatus()
        try monitorLifecycle()
        try notificationRecovery()
        try sleepAndRetry()
        try collisionRecovery()
        try editor()
        limitSuggestions()
        try automaticLimits()
        try recoveryScenarios()
        automaticCrossings()
        wearRetry()
        try notificationAndIcon()
        try fullWeek()
        expect(!Drive.supported(bus: "Virtual Interface", location: "File", medium: "Solid State"), "Disk image")
        expect(!Drive.supported(bus: "SATA", location: "Internal", medium: "Rotational"), "Rotational drive")
        expect(Drive.supported(bus: "USB", location: "External", medium: ""), "Unknown USB media")
        print("Passed: fixed and automatic limits, wear learning, health failures, locales, gaps, clocks, idle persistence, drive identity, retries, icons and charts")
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
    @MainActor
    static func automaticLimits() throws {
        func sample(_ percent: Int, _ tb: UInt64, warning: Bool = false) -> WearReading {
            WearReading(percent: percent, units: tb * 1_953_125, warning: warning)
        }
        func estimate(_ reading: WearReading?, _ previous: WearTrend = WearTrend(),
                      capacity: Double? = 1000) -> AutomaticEstimate {
            AutomaticEstimate(capacityGB: capacity, reading: reading, previous: previous, history: History())
        }
        let new = estimate(sample(0, 0))
        expect(new.limits(6)?[.day] == 100, "A new SSD has no wear slope; use a capacity estimate")
        expect(estimate(sample(0, 40)).limits(6) == new.limits(6), "No extrapolation from 0% wear")
        expect(estimate(sample(1, 40)).limits(6)?[.day] == 100, "One coarse percent cannot raise limits")
        expect(estimate(sample(2, 40)).limits(6)?[.day] == 100, "Two points still cannot raise limits")
        let first = estimate(sample(4, 40))
        expect(first.limits(6)?[.day] == 190, "Lifetime learning is capped before a measured interval")
        let flat = estimate(sample(4, 60), first.trend)
        expect(flat.trend == first.trend && flat.limits(6) == first.limits(6), "Flat wear cannot inflate limits")
        let learned = estimate(sample(7, 70), flat.trend)
        expect(learned.limits(6)?[.day] == 220 && learned.limits(6)?[.week] == 1500,
               "Learn from lifetime writes and corroborating changes in wear")
        let harsh = estimate(sample(12, 80), learned.trend)
        expect(harsh.limits(6)![.day]! < 95, "A deteriorating write-to-wear ratio limits the lifetime estimate")
        expect(estimate(sample(10, 5)).limits(6)![.day]! < 90, "Higher wear can reduce the starting estimate")
        for bad in [nil, sample(1, 2, warning: true), sample(100, 50), sample(101, 50), sample(255, 90),
                    sample(7, 0), sample(6, 75), sample(8, 60)] as [WearReading?] {
            let check = estimate(bad, learned.trend)
            expect(check.problem != nil && check.limits(6) == nil, "Bad data cannot silently generate limits")
            expect(check.problem?.canRetry == (bad == nil || bad?.units == 0),
                   "Only missing readings offer Retry, not warnings, exhausted drives or resets")
        }
        expect(estimate(sample(99, 60)).limits(15)![.day]! > 0, "Very worn but not exhausted")
        expect(estimate(sample(3, 10), capacity: nil).limits(6) == nil, "Missing capacity")
        expect(estimate(sample(3, 10), capacity: 0).limits(6) == nil, "Zero capacity")
        expect(learned.limits(0) == nil && learned.limits(16) == nil, "Invalid years")
        expect(WearReading.gb(1_953_125) == 1000 && WearReading.gb(UInt64.max).isFinite,
               "NVMe units convert to decimal GB without integer overflow")
        let intermediate = estimate(sample(9, 74), learned.trend)
        let recent = estimate(sample(12, 80), intermediate.trend)
        expect(recent.trend.enduranceGB(capacityGB: 1000) == 300_000, "Use the newest anchor at least 3 points back")
        let reset = estimate(sample(1, 2), learned.trend)
        expect(reset.limits(6) == nil && estimate(sample(3, 10), reset.trend).limits(6) == nil,
               "Quarantine mixed lifetime counters after a reset")
        expect(estimate(sample(4, 12), reset.trend).limits(6) != nil, "Recover using only post-reset deltas")
        var trend = WearTrend()
        for percent in 0..<100 {
            let result = estimate(sample(percent, UInt64(percent * 10)), trend)
            trend = result.trend
            expect(trend.valid && trend.points.count <= 4, "Constant storage through a drive's lifetime")
            for years in LimitPlan.years {
                let limits = result.limits(years)!
                let ordered = Period.allCases.compactMap { limits[$0] }
                expect(ordered.count == 5 && ordered == ordered.sorted() && ordered.first! > 0,
                       "Valid automatic limits for all wear levels and years")
            }
        }
        try checkModes(initial: first, learned: learned, declining: harsh,
                       damaged: estimate(sample(7, 72, warning: true), learned.trend))
    }

    @MainActor
    static func recoveryScenarios() throws {
        func estimate(_ percent: Int, _ tb: UInt64, _ previous: WearTrend = WearTrend(),
                      hot: Bool = false, warning: Bool = false) -> AutomaticEstimate {
            let read = WearReading(percent: percent, units: tb * 1_953_125, warning: warning,
                                   temperatureWarning: hot ? true : nil)
            return AutomaticEstimate(capacityGB: 1000, reading: read, previous: previous, history: History())
        }
        let start = estimate(7, 70)
        let drop = estimate(6, 70, start.trend)
        expect(drop.problem == .reset && drop.limits(6) == nil, "Hold rules for a suspect wear drop")
        let restored = try JSONDecoder().decode(WearTrend.self, from: JSONEncoder().encode(drop.trend))
        let rebound = estimate(7, 71, restored)
        expect(rebound.problem == nil && rebound.trend == start.trend, "A one-off drop retains prior calibration across launch")
        expect(estimate(6, 71, restored).problem == .reset, "A repeated drop stays quarantined")

        var reset = estimate(1, 2, start.trend)
        let original = reset.trend
        reset.restartLearning()
        expect(reset.restarted && reset.problem == nil && reset.limits(6) != nil &&
               original.waitingAfterReset && start.trend.points.last?.percent == 7, "Restart preview cannot edit the live profile")
        let active = try JSONDecoder().decode(WearTrend.self, from: JSONEncoder().encode(reset.trend))
        expect(active.valid && !active.waitingAfterReset && estimate(2, 6, active).limits(6) != nil,
               "Explicit restart works after switching to Fixed without reusing the old slope")
        expect(estimate(4, 5, active).trend.enduranceGB(capacityGB: 1000) < 300_000,
               "Learn again from post-reset observations")
        expect(estimate(0, 1, active).problem == .reset, "A new reset needs its own decision")
        var suspect = estimate(5, 80, start.trend)
        suspect.restartLearning()
        expect(suspect.trend.points.count == 1 && suspect.trend.points.last?.percent == 5 &&
               suspect.trend.enduranceGB(capacityGB: 1000) == 300_000, "No inflated lifetime estimate on restart")
        let thermal = estimate(7, 72, start.trend, hot: true)
        expect(thermal.problem == .temperature && thermal.problem?.canRetry == true &&
               thermal.trend == start.trend && thermal.limits(6) == nil, "Temperature alone can be retried")
        for var blocked in [thermal, estimate(7, 72, hot: true, warning: true), estimate(100, 72, hot: true)] {
            let prior = blocked.problem
            blocked.restartLearning()
            expect(blocked.problem == prior && !blocked.restarted && blocked.limits(6) == nil,
                   "Restart cannot bypass health or temperature warnings")
        }
        expect(estimate(7, 72, hot: true, warning: true).problem == .healthWarning &&
               estimate(100, 72, hot: true).problem == .worn(100), "Do not downgrade combined health warnings")

        let monitor = Monitor(storage: Storage(folder: FileManager.default.temporaryDirectory, preferences: nil))
        defer { monitor.stop() }
        var a = fixture("a") { 0 }, b = fixture("b") { 0 }
        a.stableID = nil
        b.stableID = nil
        monitor.rescan([a,b])
        let now = Int(Date().timeIntervalSince1970)
        monitor.sample(at: now)
        let first = monitor.drives[0], second = monitor.drives[1]
        let small = estimate(0, 0)
        second.profile = LimitProfile(fixed: [.hour: 77], years: 6, automatic: small.limits(6), lastRaise: now)
        monitor.refreshAutomatic(thermal, for: second, at: now)
        monitor.selectForPopover()
        expect(monitor.selected === second && second.automaticProblem == .temperature,
               "Clicking the question mark opens the affected drive")
        first.history.record(reading(now + 30, 20))
        monitor.selectForPopover()
        expect(monitor.selected === first && monitor.period == .hour, "Active write alerts take priority")
        let saved = second.profile
        monitor.applyRecovery(start, for: second)
        expect(second.automaticProblem == nil && second.profile.lastRecalculated != nil &&
               second.limits == saved.active && second.profile.fixed == saved.fixed && second.profile.lastRaise == now,
               "Saving a healthy preview clears the error without bypassing the raise cap")
        let healthy = second.profile
        monitor.applyRecovery(small, for: second)
        expect(second.profile == healthy, "An unchanged healthy preview is not an unscheduled update")
        var tiny = LimitProfile(automatic: [.minute: 0.005], lastRaise: 0)
        tiny.adjust(to: [.minute: 1], busy: false, at: 604800)
        expect(tiny.active[.minute] == 0.0055 && tiny.lastRaise == 604800, "Tiny limits can grow within the cap")
    }

    @MainActor
    static func automaticCrossings() {
        let monitor = Monitor(storage: Storage(folder: FileManager.default.temporaryDirectory, preferences: nil))
        defer { monitor.stop() }
        var bytes: UInt64 = 0, reads = 0
        var disk = fixture { reads += 1; return bytes }
        disk.stableID = nil
        monitor.rescan([disk])
        let drive = monitor.drives[0]
        func estimate(_ percent: Int, _ tb: UInt64, _ trend: WearTrend = WearTrend()) -> AutomaticEstimate {
            AutomaticEstimate(capacityGB: 1000,
                              reading: WearReading(percent: percent, units: tb * 1_953_125, warning: false),
                              previous: trend, history: History())
        }
        let old = estimate(4, 40)
        let cut = estimate(7, 43, old.trend)
        drive.profile = LimitProfile(years: 6, automatic: old.limits(6), trend: old.trend)
        var batches: [[Period]] = []
        var replies: [(Delivery) -> Void] = []
        monitor.notify = { warnings, reply in
            batches.append(warnings.map(\.period))
            replies.append(reply)
        }
        monitor.sample(at: 0)
        bytes = 3 * gb
        monitor.sample(at: 30)
        monitor.sample(at: 60)
        expect(drive.limits[.minute] == 10 && batches.isEmpty, "Under the old threshold")
        monitor.refreshAutomatic(cut, for: drive, at: 60)
        expect(drive.limits[.minute] == 2 && batches == [[.minute]] && reads == 3,
               "A cut must send immediately before a burst expires, without another counter read")
        monitor.sample(at: 61)
        expect(batches.count == 1, "Do not duplicate an in-flight crossing")
        replies[0](.accepted)
        monitor.sample(at: 62)
        expect(batches.count == 1 && drive.history.silenced == [.minute], "Keep delivery suppression")
        monitor.sample(at: 90)
        expect(drive.warnings.isEmpty && drive.history.silenced.isEmpty, "Burst expired by next normal poll")
    }

    @MainActor
    static func waitForCheck(_ drive: TrackedDrive) {
        let deadline = Date().addingTimeInterval(3)
        while drive.checking && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        expect(!drive.checking, "SMART check finished")
    }

    @MainActor
    static func wearRetry() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let monitor = Monitor(storage: Storage(folder: folder, preferences: nil))
        defer { monitor.stop() }
        let good = WearReading(percent: 4, units: 78_125_000, warning: false)
        let initial = AutomaticEstimate(capacityGB: 1000, reading: good, previous: WearTrend(), history: History())
        var device = fixture { 0 }
        device.capacityGB = 1000
        var calls = 0
        device.readWear = {
            calls += 1
            return calls < 3 ? nil : good
        }
        monitor.rescan([device])
        let drive = monitor.drives[0]
        expect(!drive.canRetry(.missingWear), "Do not offer Retry with the write counter offline")
        let unsupported = TrackedDrive(fixture { 0 }, storage: Storage(folder: folder, preferences: nil))
        unsupported.available = true
        expect(!unsupported.canRetry(.missingWear), "Do not offer Retry without SMART support")
        monitor.setProfile(LimitProfile(fixed: [.day: 30], years: 6, automatic: initial.limits(6),
                                        trend: initial.trend), for: drive)
        let saved = drive.profile
        let due = drive.lastCheck! + 86400
        monitor.retryAutomatic(for: drive, at: due - 1)
        expect(!drive.checking, "Retry cannot force an otherwise healthy update")
        monitor.scheduleAutomaticUpdates(at: due)
        waitForCheck(drive)
        expect(drive.canRetry(drive.automaticProblem) && calls == 1, "Missing SMART read offers Retry")
        monitor.retryAutomatic(for: drive, at: due + 1)
        monitor.retryAutomatic(for: drive, at: due + 2)
        waitForCheck(drive)
        expect(calls == 2 && drive.profile == saved && drive.lastCheck == due + 1,
               "One read even on double click; a failure keeps the profile and last success")
        monitor.scheduleAutomaticUpdates(at: due + 3)
        expect(!drive.checking, "No background retry loop")
        monitor.retryAutomatic(for: drive, at: due + 4)
        waitForCheck(drive)
        expect(calls == 3 && drive.automaticProblem == nil && drive.limits == saved.active &&
               drive.profile.fixed == saved.fixed && drive.profile.lastRecalculated == due + 4 &&
               drive.nextAssessment(at: due + 4) == due + 4 + 86400, "Retry recovers the daily schedule")
    }

    @MainActor
    static func checkModes(initial: AutomaticEstimate, learned: AutomaticEstimate, declining: AutomaticEstimate,
                           damaged: AutomaticEstimate) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let storage = Storage(folder: folder, preferences: preferences)
        let fixed: Limits = [.hour: 9, .week: 123]
        preferences.set(try JSONEncoder().encode(fixed), forKey: "limits.test")
        let monitor = Monitor(storage: storage)
        defer { monitor.stop() }
        var bytes: UInt64? = 0
        var device = fixture { bytes }
        device.capacityGB = 1000
        device.readWear = { learned.trend.points.last }
        monitor.rescan([device])
        let drive = monitor.drives[0]
        let now = Int(Date().timeIntervalSince1970)
        monitor.sample(at: now)
        expect(drive.limits == fixed && !drive.needsAssessment(at: now), "Older installs stay fixed and never poll SMART")
        expect(drive.automaticSchedule(at: now) == nil, "No schedule for Fixed or an unsaved preview")
        monitor.refreshAutomatic(learned, for: drive, at: now)
        expect(drive.limits == fixed, "A late automatic refresh cannot overwrite fixed values")
        let automatic = LimitProfile(fixed: fixed, years: 6, automatic: initial.limits(6), trend: initial.trend)
        monitor.setProfile(automatic, for: drive)
        let start = drive.lastCheck!
        expect(drive.profile.lastRecalculated == start && drive.nextAssessment(at: start) == start + 86400,
               "Enabling Automatic starts a 24-hour schedule")
        expect(drive.limits.count == 5 && drive.profile.fixed == fixed, "Automatic manages every period without editing fixed rules")
        expect(!drive.needsAssessment(at: start + 86399) && drive.needsAssessment(at: start + 86400),
               "Use existing timer only once a day")
        monitor.scheduleAutomaticUpdates(at: start + 86400)
        expect(!drive.needsAssessment(at: start + 86400), "No overlapping refresh")
        waitForCheck(drive)
        expect(!drive.checking && drive.profile.trend == learned.trend && drive.lastCheck == start + 86400,
               "Daily refresh reads the paired counters and learns without opening settings")
        expect(drive.limits == initial.limits(6), "No automatic increase in the first week")
        expect(drive.profile.lastRecalculated == start + 86400, "Count a successful recalculation even if limits stay unchanged")
        expect(drive.nextAssessment(at: start) == start, "After a clock rollback the next check is due now")
        let week = start + 604800
        monitor.refreshAutomatic(learned, for: drive, at: week)
        let raised = drive.limits
        expect(raised[.day] == 209 && raised[.day]! < learned.limits(6)![.day]!, "Limit a weekly increase to 10%")
        var restored = storage.profile("test")
        expect(restored == drive.profile && restored.trend == learned.trend, "Restart restores automatic settings and trend")
        restored.adjust(to: learned.limits(6)!, busy: false, at: week + 1)
        expect(restored.active == raised, "Restart does not unlock a second raise")
        let fromDisk = TrackedDrive(device, storage: storage)
        expect(fromDisk.profile == restored, "Reconnecting loads active limits and the fixed backup")
        expect(fromDisk.profile.lastRecalculated == week && fromDisk.nextAssessment(at: week + 1) == week + 1,
               "Retain the last success but check on reconnect")
        expect(storage.profile("unrelated").automatic == nil, "No cross-device learning")
        monitor.refreshAutomatic(damaged, for: drive, at: week + 10)
        expect(drive.automaticProblem != nil && drive.limits == raised, "Health warning holds last good rules")
        expect(drive.profile.lastRecalculated == week && drive.nextAssessment(at: week + 10) == week + 10 + 86400,
               "Failed attempts move the next check, not the last success")
        expect(drive.automaticSchedule(at: week + 11)?.contains("Retry") == true, "Label the next retry")
        expect(drive.profile.trend == learned.trend, "A failed read must not train the model")
        bytes = 100 * gb
        monitor.sample(at: start + 30)
        let warnings = drive.warnings.map(\.period)
        expect(!warnings.isEmpty, "Still warn while automatic updates are suspended")
        monitor.refreshAutomatic(learned, for: drive, at: week + 604800)
        expect(drive.automaticProblem == nil && drive.limits == raised && drive.warnings.map(\.period) == warnings,
               "A runaway cannot raise its own thresholds")
        monitor.refreshAutomatic(declining, for: drive, at: week + 604801)
        expect(drive.limits == declining.limits(6), "Cuts take effect even during an alert")
        var manual = drive.profile
        manual.automatic = nil
        monitor.setProfile(manual, for: drive)
        expect(drive.limits == fixed && storage.profile("test").active == fixed, "Fixed restores every prior blank and value")
        expect(drive.automaticSchedule(at: week) == nil, "Hide the schedule on return to Fixed")
        monitor.rescan([fixture { 0 }, fixture("duplicate") { 0 }])
        let other = monitor.drives[1]
        monitor.setProfile(automatic, for: other)
        expect(!other.device.persistent && storage.profile(other.id).automatic == nil &&
               storage.profile("test").active == fixed, "Ambiguous IDs are connection-only")
        monitor.scheduleAutomaticUpdates(at: week + 86400)
        monitor.rescan([])
        expect(storage.profile("test").active == fixed, "A removed drive cannot take over saved settings")
    }

    static func editor() throws {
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
        expect(parseLimits([.hour: " ", .day: "12,5"]) == [.day: 12.5], "Blank disables just one rule")
        expect(parseLimits([.minute: "", .day: "\t"]) == [:], "All rules can be disabled")
        expect(parseLimits([.hour: "0", .week: "8"]) == nil, "Invalid input must not silently disable a rule")
        for input in ["1,500", "1.500", "١٫٥٠٠", "１,５００"] {
            let fields: [Period: String] = [.week: input]
            let choice = LimitChoice.first(in: fields, confirmed: [:])
            expect(parseLimits(fields) == nil && choice?.period == .week && choice?.decimal == 1.5 &&
                   choice?.thousands == 1500, "Never silently interpret a possible thousands separator")
            expect(parseLimits(fields, confirmed: fields) == [.week: 1.5], "Explicit decimal selection")
        }
        expect(parseLimits([.minute: "0.001", .hour: "1500"]) == [.minute: 0.001, .hour: 1500], "Unambiguous limits")
        expect(parseLimits([.hour: "5.125"], confirmed: [.hour: "5.125"]) == [.hour: 5.125] &&
               parseLimits([.hour: "5.124"], confirmed: [.hour: "5.125"]) == nil, "Only unchanged saved values are preconfirmed")

        let suite = UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let storage = Storage(preferences: preferences)
        let old: Limits = [.day: 42]
        preferences.set(try JSONEncoder().encode(old), forKey: "limits.a")
        expect(storage.profile("a").fixed == old && storage.profile("a").years == 6, "Keep pre-slider limits")
        storage.save(LimitProfile(fixed: [:], years: 9), for: "b")
        expect(storage.profile("b").fixed.isEmpty && storage.profile("b").years == 9, "Persist blank fields and target")
        expect(storage.profile("a").fixed == old && storage.profile("a").years == 6, "Independent drive targets")
    }

    static func limitSuggestions() {
        func plan(_ gb: Double?, _ wear: Int?, _ years: Int = 6, _ history: History = History()) -> Limits {
            LimitPlan(capacityGB: gb, wear: wear, history: history).suggestions(years: years)
        }
        let fresh = plan(1000, 0)
        expect(fresh == [.minute: 5, .fiveMinutes: 10, .hour: 26, .day: 100, .week: 710],
               "Rounded six-year estimate with a 25% reserve")
        expect(plan(1000, nil) == fresh, "Missing wear uses a clearly labeled capacity estimate")
        expect(plan(1000, 50) == plan(500, 0) && plan(1000, 50) == plan(1000, 0, 12),
               "Half the remaining endurance or twice the years halves the budget before rounding")
        expect(plan(nil, 0).isEmpty && plan(0, nil).isEmpty && plan(1000, 100).isEmpty &&
               plan(1000, 110).isEmpty && plan(1000, 0, 0).isEmpty, "Never invent an exhausted or invalid budget")
        for size in [32.0, 250, 512, 1000, 8000] {
            for wear in [0, 25, 99] {
                for years in 1...15 {
                    let limits = plan(size, wear, years)
                    let day = size * 300 * 0.75 * Double(100 - wear) / 100 / (365.25 * Double(years))
                    let ordered = Period.allCases.compactMap { limits[$0] }
                    expect(ordered.count == 5 && ordered == ordered.sorted() && ordered.allSatisfy { $0 > 0 },
                           "Valid suggestions increase with the window")
                    expect(limits[.day]! <= day && limits[.week]! <= day * 7, "Never round over the budget")
                    expect(parseLimits(limits.mapValues(formatGB)) == limits, "Every suggestion round trips")
                }
            }
        }
        var history = History()
        history.record(reading(0, 0))
        history.record(reading(3600, 1000))
        expect(plan(1000, 0, 6, history) == fresh, "No burst inferred across sleep")
        for i in 1...120 { history.record(reading(3600 + i * 30, 1000 + UInt64(i) * 20)) }
        let busy = plan(1000, 0, 6, history)
        let quiet = LimitPlan(capacityGB: 1000, wear: 0, history: History())
        expect(quiet.suggestions(years: 6, retaining: busy) == busy, "No observations do not erase prior burst tuning")
        expect(quiet.suggestions(years: 12, retaining: busy) == quiet.suggestions(years: 12),
               "A real change to the long-term budget still lowers burst thresholds")
        expect(busy[.minute]! > fresh[.minute]! && busy[.minute]! <= 11 && busy[.fiveMinutes]! <= 21,
               "Recent activity tunes burst estimates within a hard ceiling")
        expect(busy[.day] == fresh[.day] && busy[.week] == fresh[.week], "A runaway never raises long limits")
        var spike = History()
        for i in 0...120 {
            spike.record(reading(i * 30, UInt64(i / 10) + (i >= 70 ? 500 : 0)))
        }
        expect(plan(1000, 0, 6, spike) == fresh, "A single large transfer must not skew the baseline")
    }

    static func fixture(_ name: String = "first", read: @escaping () -> UInt64?) -> Drive {
        Drive(stableID: "test", source: name, name: "External", bsd: name, isInternal: false, read: read)
    }

    @MainActor
    static func monitoringStatus() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let monitor = Monitor(storage: Storage(folder: folder, preferences: nil))
        var bytes: UInt64? = 0
        monitor.rescan([fixture { bytes }, fixture("second") { 0 }])
        let first = monitor.drives[0]
        let second = monitor.drives[1]
        expect(first.dashboardName == "first · External" && second.dashboardName == "second · External",
               "Keep duplicate drives distinguishable when the menu truncates their names")
        expect(first.monitoringStatus == nil, "Don't claim monitoring before a reading")
        first.profile.fixed = Dictionary(uniqueKeysWithValues: Period.allCases.map { ($0, 1.0) })
        second.profile.fixed = [.minute: 5]
        monitor.sample(at: 0)
        expect(monitor.selected?.monitoringStatus == "Monitoring · 5 limits active", "Count all enabled rules")
        monitor.selection = second.id
        expect(monitor.selected?.monitoringStatus == "Monitoring · 1 limit active", "Use the selected drive's rules")
        second.profile.fixed = [:]
        expect(second.monitoringStatus == "Monitoring · No limits enabled", "Monitoring can continue without alerts")
        bytes = nil
        monitor.sample(at: 30)
        expect(first.monitoringStatus == nil, "Hide status if the counter becomes unavailable")
        monitor.stop()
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
        next.drives[0].profile.fixed = [.day: 100]
        next.sample(at: 14440)
        expect(!next.protectingShortRules, "No power assertion with only long rules")
        next.drives[0].profile.fixed = [.fiveMinutes: 100]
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
        drive.profile.fixed = [.hour: 5, .day: 8]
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
        monitor.drives[0].profile.fixed = [.minute: 5]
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
        original.profile.fixed = [.hour: 42]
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
