import Foundation

// Slider movement never reads the drive.
struct LimitPlan {
    static let years = 1...15
    static let defaultYears = 6
    let capacityGB: Double?
    let wear: Int?
    private let enduranceGB: Double
    private let recent: Limits

    init(capacityGB: Double?, wear: Int?, history: History, trend: WearTrend = WearTrend()) {
        self.capacityGB = capacityGB
        self.wear = wear
        enduranceGB = trend.enduranceGB(capacityGB: capacityGB ?? 0)
        let minutes = history.buckets(.hour)
        recent = [
            .minute: Self.typicalPeak(minutes),
            .fiveMinutes: Self.typicalPeak(minutes, group: 5),
            .hour: Self.typicalPeak(history.buckets(.day))
        ]
    }

    // Non-overlapping, fully observed windows. Ignore isolated outliers, idle
    // intervals and sparse samples rather than treating a gap as a burst.
    private static func typicalPeak(_ bins: [Bucket], group: Int = 1) -> Double {
        var active: [Double] = []
        for start in stride(from: 0, through: bins.count - group, by: group) {
            let window = bins[start..<(start + group)]
            guard window.allSatisfy(\.known) else { continue }
            let gb = window.reduce(0.0) { $0 + gigabytes($1.bytes) }
            if gb > 0 { active.append(gb) }
        }
        guard active.count >= 10 else { return 0 }
        return active.sorted()[(active.count * 9 - 1) / 10]
    }

    func suggestions(years: Int, retaining current: Limits? = nil) -> Limits {
        guard Self.years.contains(years), let capacityGB, capacityGB > 0,
              (0..<100).contains(wear ?? 0) else { return [:] }
        let remaining = enduranceGB * Double(100 - (wear ?? 0)) / 100
        let daily = remaining * 0.75 / (365.25 * Double(years))
        guard daily >= 0.001, (daily * 7).isFinite else { return [:] }
        func roundDown(_ gb: Double) -> Double {
            // At most two significant digits, with 0.001 GB editor precision.
            let scale = pow(10.0, min(3, 1 - floor(log10(gb))))
            return floor(gb * scale) / scale
        }
        let day = roundDown(daily)
        let week = roundDown(daily * 7)
        func burst(_ period: Period, fraction: Double, minimum: Double) -> Double {
            let base = max(minimum, daily * fraction)
            // A quiet hour isn't evidence that normal bursts got smaller.
            // Never carry tuning across a change in the long-term budget.
            if recent[period] == 0, let current, current[.day] == day, current[.week] == week,
               let saved = current[period] {
                return min(day, (base * 2).rounded(), max(base.rounded(), saved))
            }
            let adjusted = max(base, min(base * 2, (recent[period] ?? 0) * 1.5))
            return min(day, adjusted.rounded())
        }
        return [
            .minute: burst(.minute, fraction: 0.05, minimum: 1),
            .fiveMinutes: burst(.fiveMinutes, fraction: 0.10, minimum: 2),
            .hour: burst(.hour, fraction: 0.25, minimum: 5),
            .day: day, .week: week
        ]
    }
}
