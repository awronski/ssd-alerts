import Foundation

enum Period: Int, CaseIterable, Codable, Identifiable {
    case minute = 60, fiveMinutes = 300, hour = 3600, day = 86400, week = 604800

    var id: Int { rawValue }
    static let charts: [Period] = [.hour, .day, .week]

    var label: String {
        switch self {
        case .minute: "1 min"
        case .fiveMinutes: "5 min"
        case .hour: "1h"
        case .day: "24h"
        case .week: "7d"
        }
    }

    var title: String {
        switch self {
        case .minute: "Last minute"
        case .fiveMinutes: "Last 5 minutes"
        case .hour: "Last hour"
        case .day: "Last 24 hours"
        case .week: "Last 7 days"
        }
    }

    var binCount: Int {
        switch self {
        case .minute, .fiveMinutes, .hour: 60
        case .day: 24
        case .week: 7
        }
    }
}

typealias Limits = [Period: Double]
let defaultLimits: Limits = [.minute: 5, .fiveMinutes: 10, .hour: 50, .day: 200, .week: 1200]

func gigabytes(_ bytes: UInt64) -> Double { Double(bytes) / 1_000_000_000 }

struct Reading: Codable {
    let source: String
    let time: Int
    let counter: UInt64
}

struct Bucket: Identifiable {
    let id: Int
    let start: Int
    let end: Int
    var bytes: UInt64 = 0
    var known = true
}

// Put ordinary samples at their midpoint so slight timer jitter doesn't add
// a third half-minute to a one-minute window. Keep long intervals separate:
// a change over hours of sleep is not evidence of a one-minute write spike.
struct History: Codable {
    private struct Increment: Codable {
        let from: Int
        let to: Int
        let bytes: UInt64

        var delayed: Bool { to - from > 60 }
        var timestamp: Int { delayed ? to : to - (to - from) / 2 }
        func fits(after cutoff: Int) -> Bool {
            delayed ? from >= cutoff : timestamp > cutoff
        }
    }

    private var changes: [Increment] = []
    // Only closed stretches need storage; nil also reads older checkpoints.
    private var priorCoverage: [ClosedRange<Int>]?
    private(set) var last: Reading?
    private(set) var continuousSince: Int?
    private(set) var silenced = Set<Period>()

    private mutating func closeCoverage(at end: Int) {
        guard let start = continuousSince, start < end else { return }
        if priorCoverage == nil { priorCoverage = [] }
        priorCoverage?.append(start...end)
    }

    mutating func record(_ reading: Reading) {
        var next = reading
        defer { last = next }
        if let previous = last, previous.time > next.time {
            if previous.time - next.time <= 3 {
                // A small clock correction between consecutive polls isn't a reset.
                next = Reading(source: reading.source, time: previous.time, counter: reading.counter)
            } else {
                // Keep the unambiguous past, never attribute future writes to now.
                var through = next.time
                while let change = changes.last, change.to > next.time {
                    through = min(through, change.from)
                    changes.removeLast()
                }
                closeCoverage(at: through)
                priorCoverage = priorCoverage?.compactMap { range in
                    guard range.lowerBound < through else { return nil }
                    return range.lowerBound...min(range.upperBound, through)
                }
                continuousSince = next.time
                return
            }
        }
        let cutoff = next.time - Period.week.rawValue
        if let first = priorCoverage?.first, first.upperBound <= cutoff {
            priorCoverage?.removeAll { $0.upperBound <= cutoff }
        }
        if let first = changes.first, first.to <= cutoff {
            changes.removeFirst(changes.prefix { $0.to <= cutoff }.count)
        }
        guard let previous = last, previous.source == next.source,
              next.counter >= previous.counter else {
            if let end = last?.time, end > cutoff { closeCoverage(at: end) }
            continuousSince = next.time
            return
        }
        let delta = next.counter - previous.counter
        if delta != 0 {
            changes.append(Increment(from: previous.time, to: next.time, bytes: delta))
        }
    }

    func total(_ period: Period) -> UInt64 {
        guard let last else { return 0 }
        let cutoff = last.time - period.rawValue
        var sum: UInt64 = 0
        for change in changes.reversed() {
            if change.to <= cutoff { break }
            if change.fits(after: cutoff) {
                sum += change.bytes
            }
        }
        return sum
    }

    func isPartial(_ period: Period) -> Bool {
        guard let last, let continuousSince else { return true }
        let cutoff = last.time - period.rawValue
        if continuousSince > cutoff { return true }
        return changes.first(where: { $0.to > cutoff }).map {
            $0.from < cutoff && $0.delayed
        } ?? false
    }

    func buckets(_ period: Period) -> [Bucket] {
        guard let last, let continuousSince else { return [] }
        let count = period.binCount
        let width = period.rawValue / count
        let cutoff = last.time - period.rawValue
        var bins = (0..<count).map { index in
            let start = cutoff + index * width
            let covered = start >= continuousSince || priorCoverage?.contains {
                $0.lowerBound <= start && $0.upperBound >= start + width
            } == true
            return Bucket(id: index, start: start, end: start + width, known: covered)
        }
        for change in changes where change.timestamp > cutoff {
            let index = (change.timestamp - cutoff - 1) / width
            if change.delayed && change.from < bins[index].start {
                // We know the aggregate, but not which bins received these writes.
                let first = max(0, (change.from - cutoff) / width)
                for i in first...index { bins[i].known = false }
            } else {
                bins[index].bytes += change.bytes
            }
        }
        return bins
    }

    func exceeded(_ limits: Limits) -> [Period] {
        Period.allCases.filter { period in
            guard let limit = limits[period] else { return false }
            return gigabytes(total(period)) > limit
        }
    }

    // Keep the visible warning accurate, but don't repeatedly notify near the boundary.
    mutating func due(_ limits: Limits) -> [Period] {
        var crossed: [Period] = []
        for period in Period.allCases {
            guard let limit = limits[period] else {
                silenced.remove(period)
                continue
            }
            let amount = gigabytes(total(period))
            if amount > limit && !silenced.contains(period) {
                crossed.append(period)
            } else if amount <= limit * 0.9 {
                silenced.remove(period)
            }
        }
        return crossed
    }

    // Only a request accepted by Notification Center should survive a restart as sent.
    mutating func delivered(_ period: Period) {
        silenced.insert(period)
    }

    mutating func updateLimits(from old: Limits, to new: Limits) {
        for period in Period.allCases where old[period] != new[period] {
            silenced.remove(period)
        }
    }
}
