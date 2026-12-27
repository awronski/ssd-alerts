import AppKit
import Combine

struct Warning {
    let driveID: String
    let driveName: String
    let period: Period
    let written: Double
    let limit: Double

    var detail: String {
        "\(formatGB(written)) of \(formatGB(limit)) GB"
    }
}

func formatGB(_ value: Double) -> String {
    if value > 0 && value < 0.001 { return "<0.001" }
    return value.formatted(.number.grouping(.never).precision(.fractionLength(0...(value < 0.01 ? 5 : 3))))
}

final class TrackedDrive: Identifiable {
    var device: Drive
    var id: String { device.id }
    var name: String
    var history: History
    var profile: LimitProfile
    var limits: Limits { profile.active }
    var automaticProblem: AutomaticProblem?
    private var pendingEstimate: Task<AutomaticEstimate, Never>?
    var lastCheck: Int?
    var checking = false
    var available = false
    var storageProblem = false
    var dirty = false
    var lastSaved: Int?
    var pending: [Period: UUID] = [:]
    var retry: [Period: Int] = [:]

    init(_ device: Drive, storage: Storage) {
        self.device = device
        name = device.name
        profile = device.persistent ? storage.profile(device.id) : LimitProfile()
        do {
            history = device.persistent ? try storage.load(device.id) : History()
        } catch {
            history = History()
            storageProblem = true
        }
    }

    var warnings: [Warning] {
        guard available else { return [] }
        return history.exceeded(limits).compactMap { period in
            guard let limit = limits[period] else { return nil }
            return Warning(driveID: id, driveName: name, period: period,
                           written: gigabytes(history.total(period)), limit: limit)
        }
    }

    // A launch, reconnect or clock rollback makes the next check due immediately.
    func nextAssessment(at now: Int) -> Int? {
        guard profile.automatic != nil else { return nil }
        guard let lastCheck, now >= lastCheck else { return now }
        return lastCheck + Period.day.rawValue
    }

    func needsAssessment(at now: Int) -> Bool {
        guard available, !checking, let next = nextAssessment(at: now) else { return false }
        return now >= next
    }

    func canRetry(_ problem: AutomaticProblem?) -> Bool {
        available && device.readWear != nil && problem?.canRetry == true
    }

    func adjustedProfile(to proposed: Limits, at time: Int) -> LimitProfile {
        // A running incident must not lift its own threshold or rearm an alert.
        let busy = !pending.isEmpty || !history.silenced.isEmpty ||
            limits.contains { gigabytes(history.total($0.key)) >= $0.value * 0.9 }
        var next = profile
        next.adjust(to: proposed, busy: busy, at: time)
        return next
    }

    @MainActor
    func estimate() async -> AutomaticEstimate {
        // Opening Settings during a scheduled check must not open a second SMART client.
        if let pendingEstimate { return await pendingEstimate.value }
        let device = device, history = history, trend = profile.trend
        let task = Task.detached(priority: .utility) {
            AutomaticEstimate(capacityGB: device.capacityGB, reading: device.readWear?(),
                              previous: trend, history: history)
        }
        pendingEstimate = task
        defer { pendingEstimate = nil }
        return await task.value
    }

    func sample(at time: Int) -> [Warning] {
        guard let bytes = device.read() else {
            available = false
            return []
        }
        available = true
        let old = history.last
        history.record(Reading(source: device.source, time: time, counter: bytes))
        if (old?.time ?? time) > time { retry.removeAll(); dirty = true }
        if old?.counter != bytes || old?.source != device.source { dirty = true }
        return dueWarnings(at: time)
    }

    // Re-evaluate the existing sample after a cut. The next poll may already
    // be outside a short window. Keep the normal delivery and retry guards.
    func dueWarnings(at time: Int) -> [Warning] {
        let prior = history.silenced
        let due = history.due(limits)
        if history.silenced != prior { dirty = true }
        if !pending.isEmpty { pending = pending.filter { due.contains($0.key) } }
        if !retry.isEmpty { retry = retry.filter { due.contains($0.key) } }
        let crossed = due.filter { pending[$0] == nil && time >= (retry[$0] ?? 0) }
        return crossed.isEmpty ? [] : warnings.filter { crossed.contains($0.period) }
    }
}

@MainActor
final class Monitor: ObservableObject {
    @Published private(set) var drives: [TrackedDrive] = []
    @Published var selection: String?
    @Published var period: Period = .day
    @Published var notificationProblem: String?
    @Published var missingDrive = false
    @Published var settings = false
    var refreshIcon: () -> Void = {}
    var notify: ([Warning], @escaping (Delivery) -> Void) -> Void = { _, reply in reply(.failed) }
    private var activity: NSObjectProtocol?
    private var conflicts: Set<String>
    private var timer: Timer?
    private var observer: DriveObserver?
    private var refreshTask: DispatchWorkItem?
    private let storage: Storage
    private let writer = DispatchQueue(label: "history", qos: .utility)
    private var lastScan = 0

    init(storage: Storage = Storage()) {
        self.storage = storage
        conflicts = Set(storage.preferences?.stringArray(forKey: "ambiguousDrives") ?? [])
    }

    var selected: TrackedDrive? {
        drives.first { $0.id == selection } ?? drives.first
    }
    var warnings: [Warning] { drives.flatMap(\.warnings) }

    func selectForPopover() {
        if let warning = warnings.first {
            show(warning.driveID, period: warning.period)
        } else if let problem = drives.first(where: { $0.automaticProblem != nil }) ?? drives.first(where: { !$0.available }) {
            selection = problem.id
        }
    }

    func start() {
        observer = DriveObserver { [weak self] in self?.queueDiscovery() }
        poll(discover: true)
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        timer.tolerance = 3
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(woke(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(sleeping(_:)), name: NSWorkspace.willSleepNotification, object: nil)
    }

    @objc private func woke(_ note: Notification) { poll(discover: true) }
    @objc private func sleeping(_ note: Notification) {
        prepareForSleep(at: Int(Date().timeIntervalSince1970))
    }

    func prepareForSleep(at now: Int) {
        sample(at: now)
        flush()
    }

    private func queueDiscovery() {
        refreshTask?.cancel()
        let task = DispatchWorkItem { [weak self] in self?.poll(discover: true) }
        refreshTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: task)
    }

    func rescan(_ devices: [Drive]) {
        let priorCount = conflicts.count
        let found = Drive.resolve(devices, conflicts: &conflicts)
        if priorCount != conflicts.count {
            storage.preferences?.set(Array(conflicts), forKey: "ambiguousDrives")
        }
        let existing = Dictionary(uniqueKeysWithValues: drives.map { ($0.device.source, $0) })
        for drive in drives where !found.contains(where: { $0.source == drive.device.source }) {
            checkpoint(drive, force: true)
        }
        drives = found.map { device in
            if let current = existing[device.source] {
                if current.id != device.id {
                    if selection == current.id { selection = device.id }
                    current.device = device
                }
                return current
            }
            return writer.sync { TrackedDrive(device, storage: storage) }
        }
        for drive in drives {
            let duplicate = found.contains { $0.id != drive.id && $0.name == drive.device.name }
            drive.name = drive.device.name + (duplicate ? " · " + drive.device.bsd : "")
        }
        if selected?.id != selection {
            settings = false
            selection = selected?.id
        }
    }

    private func poll(discover: Bool = false) {
        let now = Int(Date().timeIntervalSince1970)
        if discover || observer == nil || drives.isEmpty || drives.contains(where: { !$0.available })
            || now - lastScan >= 900 || now < lastScan {
            if let found = Drive.discover() { rescan(found) }
            lastScan = now
        }
        sample(at: now)
        scheduleAutomaticUpdates(at: now)
    }

    func scheduleAutomaticUpdates(at now: Int) {
        for drive in drives where drive.needsAssessment(at: now) {
            startAssessment(for: drive, at: now)
        }
    }

    func retryAutomatic(for drive: TrackedDrive, at now: Int = Int(Date().timeIntervalSince1970)) {
        guard drives.contains(where: { $0 === drive }), drive.profile.automatic != nil,
              !drive.checking, drive.canRetry(drive.automaticProblem) else { return }
        startAssessment(for: drive, at: now)
    }

    private func startAssessment(for drive: TrackedDrive, at now: Int) {
        objectWillChange.send()
        drive.checking = true
        let previous = drive.profile, id = drive.id
        Task { [weak self] in
            let estimate = await drive.estimate()
            guard drive.checking else { return } // stop() cancelled this check
            self?.objectWillChange.send()
            drive.checking = false
            guard let self, self.drives.contains(where: { $0 === drive }),
                  drive.id == id, drive.profile == previous else { return }
            self.refreshAutomatic(estimate, for: drive, at: now)
        }
    }

    // Saving a recovered preview with an unchanged target is a normal
    // assessment, not a new profile: preserve the raise cap and sent alerts.
    func applyRecovery(_ estimate: AutomaticEstimate, for drive: TrackedDrive) {
        guard drives.contains(where: { $0 === drive }), !drive.checking,
              drive.automaticProblem != nil || estimate.restarted,
              estimate.limits(drive.profile.years) != nil else { return }
        refreshAutomatic(estimate, for: drive, at: Int(Date().timeIntervalSince1970))
    }

    func refreshAutomatic(_ estimate: AutomaticEstimate, for drive: TrackedDrive, at time: Int) {
        guard let current = drive.profile.automatic, drive.available else { return }
        objectWillChange.send()
        drive.lastCheck = time
        let previous = drive.profile
        drive.profile.trend = estimate.trend
        if let proposed = estimate.limits(previous.years, retaining: current) {
            drive.automaticProblem = nil
            drive.profile = drive.adjustedProfile(to: proposed, at: time)
            drive.profile.lastRecalculated = time
            if current.contains(where: { (drive.limits[$0.key] ?? $0.value) < $0.value }) {
                let alerts = drive.dueWarnings(at: time)
                if !alerts.isEmpty { send(alerts, for: drive, at: time) }
            }
        } else {
            drive.automaticProblem = estimate.problem ?? .noEstimate
        }
        if drive.device.persistent && drive.profile != previous {
            storage.save(drive.profile, for: drive.id)
        }
        refreshIcon()
    }

    // Keep App Nap from delaying short rules, without preventing idle system sleep.
    // Long windows can tolerate timer coalescing; use no assertion in that case.
    var protectingShortRules: Bool { activity != nil }
    private func protectShortRules(_ enabled: Bool) {
        guard enabled != protectingShortRules else { return }
        if enabled {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                            reason: "Monitor short SSD write limits")
        } else if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    func sample(at now: Int) {
        objectWillChange.send()
        for drive in drives {
            let prior = drive.history.silenced
            let alerts = drive.sample(at: now)
            if !alerts.isEmpty { send(alerts, for: drive, at: now) }
            if drive.lastSaved == nil { drive.lastSaved = now }
            if let saved = drive.lastSaved, prior != drive.history.silenced || now - saved >= 900 || now < saved {
                checkpoint(drive)
            }
        }
        protectShortRules(drives.contains {
            $0.available && ($0.limits[.minute] != nil || $0.limits[.fiveMinutes] != nil)
        })
        refreshIcon()
    }

    private func send(_ alerts: [Warning], for drive: TrackedDrive, at time: Int) {
        let token = UUID()
        for alert in alerts { drive.pending[alert.period] = token }
        notify(alerts) { [weak self, weak drive] outcome in
            guard let self, let drive, self.drives.contains(where: { $0 === drive }) else { return }
            self.objectWillChange.send()
            for alert in alerts where drive.pending[alert.period] == token {
                let period = alert.period
                drive.pending[period] = nil
                switch outcome {
                case .accepted:
                    drive.history.delivered(period)
                    drive.retry[period] = nil
                    drive.dirty = true
                case .pending:
                    drive.retry[period] = nil
                case .blocked, .failed:
                    // Allow the next 30s tick even when the failing poll fired late.
                    drive.retry[period] = time + (outcome == .blocked ? 300 : 25)
                }
            }
            if outcome == .accepted { self.checkpoint(drive) }
        }
    }

    func setProfile(_ profile: LimitProfile, for drive: TrackedDrive) {
        guard drives.contains(where: { $0 === drive }) else { return }
        let limits = profile.active
        for period in Period.allCases where drive.limits[period] != limits[period] {
            drive.retry[period] = nil
            drive.pending[period] = nil
        }
        drive.history.updateLimits(from: drive.limits, to: limits)
        drive.profile = profile
        drive.automaticProblem = nil
        let now = Int(Date().timeIntervalSince1970)
        drive.lastCheck = profile.automatic == nil ? nil : now
        drive.profile.lastRecalculated = drive.lastCheck
        drive.profile.lastRaise = drive.lastCheck
        if drive.device.persistent { storage.save(drive.profile, for: drive.id) }
        drive.dirty = true
        settings = false
        sample(at: now)
        checkpoint(drive)
    }

    func show(_ id: String, period: Period) {
        settings = false
        missingDrive = !drives.contains { $0.id == id }
        guard !missingDrive else { return }
        selection = id
        self.period = Period.charts.contains(period) ? period : .hour
    }

    private func checkpoint(_ drive: TrackedDrive, force: Bool = false) {
        guard drive.device.persistent, let time = drive.history.last?.time,
              drive.dirty || (force && time != drive.lastSaved) else { return }
        drive.dirty = false
        drive.lastSaved = time
        let snapshot = drive.history
        let id = drive.id
        writer.async { [folder = storage.folder, weak self] in
            let failed: Bool
            do {
                try Storage(folder: folder, preferences: nil).save(snapshot, for: id)
                failed = false
            } catch { failed = true }
            DispatchQueue.main.async { [weak self] in
                guard let self, let drive = self.drives.first(where: { $0.id == id }) else { return }
                self.objectWillChange.send()
                drive.storageProblem = failed
                if failed { drive.dirty = true }
            }
        }
    }

    func flush() {
        for drive in drives { checkpoint(drive, force: true) }
        writer.sync {}
    }

    func stop() {
        timer?.invalidate()
        refreshTask?.cancel()
        for drive in drives { drive.checking = false }
        protectShortRules(false)
        flush()
    }
}
