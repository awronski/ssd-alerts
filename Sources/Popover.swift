import AppKit
import ServiceManagement
import SwiftUI

private let warningText = Color(nsColor: NSColor(name: nil) { appearance in
    if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua { return .systemOrange }
    return NSColor(srgbRed: 0.68, green: 0.23, blue: 0.01, alpha: 1)
})

// Normalize localized digits and decimal marks without interpreting grouping separators.
func parseLimit(_ input: String) -> Double? {
    var text = ""
    for char in input.trimmingCharacters(in: .whitespacesAndNewlines) {
        if char == "." || char == "," || char == "٫" {
            text.append(".")
        } else if char.isNumber, let digit = char.wholeNumberValue, (0...9).contains(digit) {
            text += String(digit)
        } else { return nil }
    }
    guard let n = Double(text), n.isFinite, n >= 0.001,
          text.firstIndex(of: ".").map({ text.distance(from: $0, to: text.endIndex) <= 4 }) ?? true
    else { return nil }
    return n
}

// A single separator followed by three digits could be a decimal or a
// thousands separator. Resolve it explicitly, including for pasted numbers.
struct LimitChoice {
    let period: Period
    let decimal: Double
    var thousands: Double { (decimal * 1000).rounded() }

    static func first(in fields: [Period: String], confirmed: [Period: String]) -> LimitChoice? {
        for period in Period.allCases {
            guard let field = fields[period], confirmed[period] != field,
                  let value = parseLimit(field), value >= 1 && value < 1000 else { continue }
            let text = field.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = text.split(whereSeparator: { ".,٫".contains($0) })
            if parts.count == 2, parts[0].count <= 3, parts[1].count == 3 {
                return LimitChoice(period: period, decimal: value)
            }
        }
        return nil
    }
}

func parseLimits(_ fields: [Period: String], confirmed: [Period: String] = [:]) -> Limits? {
    guard LimitChoice.first(in: fields, confirmed: confirmed) == nil else { return nil }
    var result: Limits = [:]
    for (period, field) in fields {
        if field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
        guard let value = parseLimit(field) else { return nil }
        result[period] = value
    }
    return result
}

private struct LimitsEditor: View {
    @ObservedObject var monitor: Monitor
    let drive: TrackedDrive
    @State private var automatic: Bool
    @State private var estimate: AutomaticEstimate?
    @State private var years: Double
    @State private var fields: [Period: String]
    @State private var confirmed: [Period: String]
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var loginMessage: String?

    init(monitor: Monitor, drive: TrackedDrive) {
        self.monitor = monitor
        self.drive = drive
        _automatic = State(initialValue: drive.profile.automatic != nil)
        _years = State(initialValue: Double(drive.profile.years))
        let saved = drive.profile.fixed.mapValues(formatGB)
        _fields = State(initialValue: saved)
        _confirmed = State(initialValue: saved)
    }

    private var driveInfo: String {
        guard let gb = drive.device.capacityGB, gb > 0 else { return "Capacity unavailable" }
        let size = gb >= 1000 ? "\(formatGB((gb / 10).rounded() / 100)) TB" : "\(formatGB(gb.rounded())) GB"
        if automatic, let wear = estimate?.plan.wear { return "\(size) · \(wear)% wear" }
        return size
    }

    private func save(_ limits: Limits) {
        var profile = drive.profile
        if automatic, let estimate {
            if profile.automatic != nil && profile.years == Int(years) {
                monitor.applyRecovery(estimate, for: drive)
                monitor.settings = false
                return
            }
            profile.years = Int(years)
            profile.automatic = limits
            profile.trend = estimate.trend
        } else {
            profile.automatic = nil
            profile.fixed = limits
        }
        monitor.setProfile(profile, for: drive)
    }

    var body: some View {
        let current = drive.profile.years == Int(years) ? drive.profile.automatic : nil
        let calculated = drive.available ? estimate?.limits(Int(years), retaining: current) : nil
        let limits: Limits? = {
            guard automatic else { return parseLimits(fields, confirmed: confirmed) }
            guard let calculated else { return nil }
            if current != nil && (drive.automaticProblem != nil || estimate?.restarted == true) {
                return drive.adjustedProfile(to: calculated, at: Int(Date().timeIntervalSince1970)).active
            }
            return current ?? calculated
        }()
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("Write limits").font(.headline)
                Spacer()
                Text(driveInfo).font(.caption).foregroundStyle(.secondary)
            }
            Picker("Limit mode", selection: $automatic) {
                Text("Fixed").tag(false)
                Text("Automatic").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if automatic {
                HStack {
                    Text("Target life")
                    Slider(value: $years, in: Double(LimitPlan.years.lowerBound)...Double(LimitPlan.years.upperBound), step: 1)
                        .accessibilityLabel("Target remaining years")
                        .accessibilityValue(years == 1 ? "1 year" : "\(Int(years)) years")
                    Text(years == 1 ? "1 more year" : "\(Int(years)) more years")
                        .monospacedDigit().frame(width: 94, alignment: .trailing)
                }
                .disabled(estimate?.problem != nil || estimate == nil)
                .help("Estimates reserve 25% of the remaining write allowance. Not a lifespan guarantee.")
            }
            ForEach(Period.allCases) { period in
                HStack {
                    Text(period.title)
                    Spacer()
                    if automatic {
                        let value = limits?[period] ?? drive.profile.automatic?[period]
                        Text(value.map { formatGB($0) + " GB" } ?? "—").monospacedDigit()
                    } else {
                        TextField("Off", text: Binding(get: { fields[period] ?? "" }, set: {
                            confirmed[period] = nil
                            fields[period] = $0
                        }))
                            .multilineTextAlignment(.trailing).frame(width: 95).textFieldStyle(.roundedBorder)
                            .accessibilityLabel(period.title + " in GB")
                        Text("GB").foregroundStyle(.secondary)
                    }
                }.frame(minHeight: 24)
            }
            if automatic {
                VStack(alignment: .leading, spacing: 3) {
                    let schedule = drive.automaticSchedule(at: Int(Date().timeIntervalSince1970))
                    if let estimate {
                        if limits == nil {
                            Text((!drive.available ? "Write counter unavailable." :
                                  (estimate.problem ?? .noEstimate).message) +
                                 (drive.profile.automatic == nil ? " Use Fixed." : " Keeping previous limits."))
                                .foregroundStyle(warningText)
                        } else {
                            Text(estimate.trend.basis + (schedule == nil ? " · Updates daily" : ""))
                        }
                    } else {
                        Text("Checking drive…")
                    }
                    if let schedule {
                        Text(schedule).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                    }
                }.font(.caption).foregroundStyle(.secondary)
            } else if let choice = LimitChoice.first(in: fields, confirmed: confirmed) {
                HStack {
                    Text(choice.period.title + ":").foregroundStyle(warningText)
                    Button(formatGB(choice.decimal) + " GB") {
                        let text = formatGB(choice.decimal)
                        fields[choice.period] = text
                        confirmed[choice.period] = text
                    }
                    Text("or")
                    Button(formatGB(choice.thousands) + " GB") {
                        fields[choice.period] = formatGB(choice.thousands)
                    }
                }.font(.caption).controlSize(.small)
            } else if limits == nil {
                Text("Enter positive GB values with up to 3 decimal places.").font(.caption).foregroundStyle(warningText)
            } else {
                Text("Leave a field blank to turn that alert off.").font(.caption).foregroundStyle(.secondary)
            }
            if !drive.device.persistent {
                Text("No unique drive ID. Settings and history apply to this connection only.").font(.caption)
            }
            HStack {
                if automatic && drive.canRetry(estimate?.problem) {
                    Button("Retry") { estimate = nil }
                        .help("Read SSD wear again without changing saved limits.")
                } else if automatic && drive.available && estimate?.problem == .reset {
                    Button("Restart learning") { estimate?.restartLearning() }
                        .help("Preview a fresh capacity estimate. Only Save limits replaces the old wear trend.")
                }
                Spacer()
                Button("Cancel") { monitor.settings = false }
                Button("Save limits") {
                    if let limits { save(limits) }
                }.disabled(limits == nil || (automatic && drive.checking)).keyboardShortcut(.defaultAction)
            }
            Divider()
            Toggle("Open SSD Alerts at login", isOn: Binding(get: { login }, set: { on in
                do {
                    if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                    loginMessage = nil
                } catch { loginMessage = "Could not update Login Items." }
                login = SMAppService.mainApp.status == .enabled
                if SMAppService.mainApp.status == .requiresApproval {
                    loginMessage = "Allow SSD Alerts in System Settings → Login Items."
                }
            }))
            if let loginMessage { Text(loginMessage).font(.caption) }
        }
        .onChange(of: drive.lastCheck) { estimate = nil }
        .task(id: automatic && estimate == nil) {
            guard automatic, estimate == nil else { return }
            let result = await drive.estimate()
            if !Task.isCancelled { estimate = result }
        }
    }
}

struct Dashboard: View {
    let history: History
    let limits: Limits
    @Binding var period: Period
    let configure: () -> Void

    var body: some View {
        let active = history.exceeded(limits)
        let display = history.last != nil && (history.continuousSince != history.last?.time || history.total(.week) > 0)
        let amount = gigabytes(history.total(period))
        let alert = active.contains(period)
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Data written").fontWeight(.medium)
                Spacer()
                if !display {
                    Text("Waiting for a second reading").font(.caption)
                } else if history.isPartial(period) {
                    Text("Partial history").font(.caption).help("Only observed writes are included. Grey marks indicate missing data.")
                }
            }
            .foregroundStyle(.secondary)
            HStack(spacing: 0) {
                ForEach(Period.charts) { item in
                    let selected = item == period
                    let color: Color = active.contains(item) ? warningText : .blue
                    Button { period = item } label: {
                        VStack(spacing: 5) {
                            Text(item.title).font(.system(size: 12, weight: .medium))
                                .foregroundStyle(active.contains(item) || selected ? color : .secondary)
                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                let value = gigabytes(history.total(item))
                                Text(display ? (value > 0 && value < 0.1 ? "<0.1" :
                                    value.formatted(.number.grouping(.never).precision(.fractionLength(1)))) : "—")
                                    .font(.system(size: 21, weight: .semibold).monospacedDigit())
                                Text("GB").font(.system(size: 13, weight: .semibold))
                            }
                            .lineLimit(1).minimumScaleFactor(0.65)
                            .foregroundStyle(active.contains(item) || selected ? color : .primary)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                        .background(selected ? (active.contains(item) ? Color.orange : .blue).opacity(0.14) : .clear,
                                    in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(display ? "\(formatGB(gigabytes(history.total(item)))) GB" : "Waiting for a second reading")
                }
            }
            .overlay { RoundedRectangle(cornerRadius: 12).stroke(.secondary.opacity(0.25), lineWidth: 0.7) }
            WriteChart(period: period, buckets: history.buckets(period), alert: alert)
                .id(period).padding(.top, 6)
            Divider()
            if let limit = limits[period] {
                VStack(spacing: 9) {
                    HStack {
                        Label(period.label + (alert ? " limit exceeded" : " limit"),
                              systemImage: alert ? "exclamationmark.triangle.fill" : "bell")
                            .foregroundStyle(alert ? warningText : .primary)
                        Spacer()
                        Text("\(display ? formatGB(amount) : "—") of \(formatGB(limit)) GB")
                            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
                    }
                    ProgressView(value: min(amount / limit, 1.0)).tint(alert ? .orange : .blue)
                }
            } else {
                Button("Set a \(period.label) limit…", action: configure).buttonStyle(.link)
            }
        }
    }
}

extension TrackedDrive {
    func automaticSchedule(at now: Int) -> String? {
        guard let next = nextAssessment(at: now) else { return nil }
        func stamp(_ time: Int) -> String {
            Date(timeIntervalSince1970: TimeInterval(time)).formatted(.dateTime.month(.abbreviated).day().hour().minute())
        }
        let last = profile.lastRecalculated.map(stamp) ?? "—"
        let upcoming: String
        if checking { upcoming = "Checking now…" }
        else if !available { upcoming = "Next when available" }
        else if next <= now { upcoming = "Due now" }
        else { upcoming = (automaticProblem == nil ? "Next " : "Retry ") + stamp(next) }
        return "Recalculated \(last)  ·  \(upcoming)"
    }

    // The compact macOS menu truncates the end, so put the disk ID first for duplicate names.
    var dashboardName: String {
        name == device.name ? name : "\(device.bsd) · \(device.name)"
    }

    var monitoringStatus: String? {
        guard available else { return nil }
        if profile.automatic != nil { return "Monitoring · \(limits.count) auto limits" }
        switch limits.count {
        case 0: return "Monitoring · No limits enabled"
        case 1: return "Monitoring · 1 limit active"
        default: return "Monitoring · \(limits.count) limits active"
        }
    }
}

struct Popover: View {
    @ObservedObject var monitor: Monitor

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            if monitor.missingDrive {
                Label("The drive from this alert is no longer available.", systemImage: "externaldrive.badge.questionmark")
                    .font(.caption).foregroundStyle(warningText)
            }
            if let drive = monitor.selected {
                HStack {
                    Menu {
                        ForEach(monitor.drives) { other in
                            Button {
                                monitor.missingDrive = false
                                monitor.selection = other.id
                            } label: {
                                Label(other.dashboardName, systemImage:
                                    !other.warnings.isEmpty ? "exclamationmark.triangle.fill" :
                                    (other.automaticProblem != nil || !other.available ? "questionmark.diamond" :
                                        (drive.id == other.id ? "checkmark" : "internaldrive")))
                            }
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: drive.device.isInternal ? "internaldrive" : "externaldrive")
                            Text(drive.dashboardName).lineLimit(1).fontWeight(.semibold)
                        }.font(.system(size: 17))
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize(horizontal: false, vertical: true)
                    .help(drive.dashboardName)
                    .disabled(monitor.settings)
                    Spacer()
                    if !monitor.settings {
                        if let status = drive.monitoringStatus {
                            HStack(spacing: 5) {
                                Circle().fill(drive.automaticProblem != nil ? Color.orange : drive.limits.isEmpty ? .gray : .green)
                                    .frame(width: 6, height: 6).accessibilityHidden(true)
                                Text(status).font(.caption).foregroundStyle(.secondary)
                            }
                            .fixedSize()
                        }
                        Button { monitor.settings = true } label: {
                            Image(systemName: "gearshape").font(.system(size: 17))
                        }.buttonStyle(.plain).help("Settings")
                    }
                }
                if monitor.settings {
                    LimitsEditor(monitor: monitor, drive: drive).id(drive.id)
                } else if drive.available {
                    Dashboard(history: drive.history, limits: drive.limits, period: $monitor.period) {
                        monitor.settings = true
                    }
                } else {
                    Label("Write counter unavailable", systemImage: "questionmark.diamond")
                }
                if !monitor.settings {
                    ForEach(monitor.warnings.filter { $0.driveID != drive.id || $0.period != monitor.period },
                            id: \.warningKey) { warning in
                        Button {
                            monitor.show(warning.driveID, period: warning.period)
                        } label: {
                            Label("\(warning.driveName) · \(warning.period.label) · \(warning.detail)",
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(warningText)
                        }.buttonStyle(.plain)
                    }
                }
                if !monitor.settings, let problem = drive.automaticProblem {
                    HStack {
                        Text(problem.message + " Keeping previous limits.").foregroundStyle(warningText)
                        if drive.canRetry(problem) {
                            Button(drive.checking ? "Checking…" : "Retry") {
                                monitor.retryAutomatic(for: drive)
                            }
                            .buttonStyle(.link).disabled(drive.checking)
                            .help("Retry the automatic limit update for this drive.")
                        }
                    }.font(.caption)
                }
                if drive.storageProblem {
                    Text("History storage unavailable. Monitoring continues in memory.").font(.caption).foregroundStyle(.orange)
                }
            } else {
                Label("No supported physical drives found", systemImage: "externaldrive.badge.questionmark")
            }
            if let problem = monitor.notificationProblem {
                Label(problem, systemImage: "bell.slash").font(.caption).foregroundStyle(.secondary)
            } else if monitor.drives.contains(where: { !$0.retry.isEmpty }) {
                Label("Notification not sent · Retrying while over limit", systemImage: "bell.slash")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Button("Open Activity Monitor") {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
            }.buttonStyle(.plain).font(.callout).foregroundStyle(.secondary)
        }
        .padding(18).frame(width: 394).fixedSize(horizontal: false, vertical: true)
    }
}

private extension Warning {
    var warningKey: String { driveID + period.label }
}
