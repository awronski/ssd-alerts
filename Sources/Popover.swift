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

private struct LimitsEditor: View {
    @ObservedObject var monitor: Monitor
    let drive: TrackedDrive
    @State private var enabled: Set<Period>
    @State private var fields: [Period: String]
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var loginMessage: String?

    init(monitor: Monitor, drive: TrackedDrive) {
        self.monitor = monitor
        self.drive = drive
        _enabled = State(initialValue: Set(drive.limits.keys))
        _fields = State(initialValue: defaultLimits.merging(drive.limits) { _, current in current }.mapValues(formatGB))
    }

    private var limits: Limits {
        var result: Limits = [:]
        for period in enabled {
            if let value = parseLimit(fields[period] ?? "") {
                result[period] = value
            }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Write limits").font(.headline)
            ForEach(Period.allCases) { period in
                HStack {
                    Toggle(period.title, isOn: Binding(get: { enabled.contains(period) }, set: { on in
                        if on { enabled.insert(period) } else { enabled.remove(period) }
                    }))
                    Spacer()
                    TextField("GB", text: Binding(get: { fields[period] ?? "" },
                                                  set: { fields[period] = $0 }))
                        .multilineTextAlignment(.trailing)
                        .frame(width: 105)
                        .textFieldStyle(.roundedBorder)
                        .disabled(!enabled.contains(period))
                        .accessibilityLabel(period.title + " in GB")
                    Text("GB").foregroundStyle(.secondary)
                }
            }
            if limits.count != enabled.count {
                Text("Enter positive GB values with up to 3 decimal places.").font(.caption).foregroundStyle(warningText)
            }
            if !drive.device.persistent {
                Text("No unique drive ID. Settings and history apply to this connection only.").font(.caption)
            }
            HStack {
                Button("Cancel") { monitor.settings = false }
                Spacer()
                Button("Save limits") { monitor.setLimits(limits, for: drive) }
                    .disabled(limits.count != enabled.count).keyboardShortcut(.defaultAction)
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
                                Label(other.name, systemImage:
                                    !other.warnings.isEmpty ? "exclamationmark.triangle.fill" :
                                    (drive.id == other.id ? "checkmark" : "internaldrive"))
                            }
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: drive.device.isInternal ? "internaldrive" : "externaldrive")
                            Text(drive.name).lineLimit(1).fontWeight(.semibold)
                        }.font(.system(size: 17))
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize(horizontal: false, vertical: true)
                    .disabled(monitor.settings)
                    Spacer()
                    if !monitor.settings {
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
