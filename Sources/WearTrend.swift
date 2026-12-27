import Foundation

struct WearReading: Codable, Equatable {
    let percent: Int
    let units: UInt64
    let warning: Bool
    var temperatureWarning: Bool?

    // SMART Data Units Written are thousands of 512-byte units, not sectors.
    static func gb(_ units: UInt64) -> Double { Double(units) * 0.000512 }
}

struct WearTrend: Codable, Equatable {
    private(set) var points: [WearReading] = []
    private(set) var reset = false
    // Optional so existing profiles decode without migration.
    private var possibleDrop: WearReading?
    private var capacityFallback: Bool?

    var valid: Bool {
        func usable(_ reading: WearReading) -> Bool {
            (0..<100).contains(reading.percent) && reading.units > 0 && !reading.warning && reading.temperatureWarning != true
        }
        return points.count <= 4 && points.allSatisfy(usable) && possibleDrop.map(usable) != false
            && zip(points, points.dropFirst()).allSatisfy { $0.percent < $1.percent && $0.units <= $1.units }
    }

    mutating func record(_ reading: WearReading) {
        guard reading.units > 0 else { return }
        let priorDrop = possibleDrop
        possibleDrop = nil
        if let last = points.last {
            // A one-off lower percentage with a forward write counter may be
            // a gauge correction. Hold limits, but don't discard the good trend.
            if reading.percent < last.percent && reading.units >= last.units && priorDrop == nil {
                possibleDrop = reading
                return
            }
            if reading.units < last.units || reading.percent < last.percent {
                // The counters may no longer cover the same lifetime.
                points = []
                reset = true
                capacityFallback = nil
                if let priorDrop, priorDrop.units <= reading.units && priorDrop.percent < reading.percent {
                    points.append(priorDrop)
                }
            } else if reading.percent == last.percent {
                return // Never learn higher endurance from a stuck gauge.
            }
        }
        points.append(reading)
        if points.count > 4 { points.removeFirst() }
    }

    private var anchor: WearReading? {
        guard let last = points.last else { return nil }
        return points.last { last.percent - $0.percent >= 3 }
    }

    var waitingAfterReset: Bool { possibleDrop != nil || (reset && anchor == nil && capacityFallback != true) }

    // Explicit opt-in only. Do not trust the lifetime ratio after a reset;
    // use capacity until a fresh three-point interval is available.
    mutating func restartLearning() {
        guard waitingAfterReset else { return }
        if let possibleDrop { points = [possibleDrop] }
        possibleDrop = nil
        reset = true
        capacityFallback = true
    }

    var basis: String {
        if anchor != nil { return "Learned from changes in writes and wear" }
        if reset { return "Learning · using a capacity estimate" }
        if let p = points.last?.percent, p >= 3 { return "Estimated from lifetime writes and wear" }
        return "Learning · using a capacity estimate"
    }

    func enduranceGB(capacityGB: Double) -> Double {
        let base = capacityGB * 300
        if possibleDrop != nil || (reset && anchor == nil) { return base }
        guard let last = points.last, last.percent >= 3 else { return base }
        // Five prior percentage points damp noisy lifetime readings. Require
        // observed progress before allowing more than twice the starting value.
        let lifetime = (5 * base + 100 * WearReading.gb(last.units)) / Double(last.percent + 5)
        guard let start = anchor else { return min(lifetime, base * 2) }
        // Allow one point of quantization error. Use a recent interval to
        // temper optimistic lifetime figures if a workload gets harsher.
        let change = Double(last.percent - start.percent)
        let writes = 100 * WearReading.gb(last.units - start.units)
        let recent = max(writes / (change + 1), min(base, writes / (change - 1)))
        return min(reset ? recent : min(recent, lifetime), base * 3)
    }
}

enum AutomaticProblem: Equatable {
    case missingWear, missingWrites, temperature, healthWarning, worn(Int), reset, noEstimate

    var canRetry: Bool { self == .missingWear || self == .missingWrites || self == .temperature }

    var message: String {
        switch self {
        case .missingWear: return "SSD wear data unavailable."
        case .missingWrites: return "Lifetime write counter unavailable."
        case .temperature: return "SSD temperature outside normal range. Retry when stable."
        case .healthWarning: return "SSD health warning. Back up your data and check the drive."
        case .worn(let percent): return "Drive reports \(percent)% wear. Check the drive."
        case .reset: return "SSD counters changed. Waiting for consistent readings."
        case .noEstimate: return "Cannot estimate remaining writes."
        }
    }
}

// A single paired SMART snapshot powers all slider positions and all periods.
struct AutomaticEstimate {
    private(set) var trend: WearTrend
    let plan: LimitPlan
    private(set) var problem: AutomaticProblem?
    private(set) var restarted = false

    init(capacityGB: Double?, reading: WearReading?, previous: WearTrend, history: History) {
        var trend = previous
        if let reading {
            if reading.warning {
                problem = .healthWarning
            } else if !(0..<100).contains(reading.percent) {
                problem = .worn(reading.percent)
            } else if reading.temperatureWarning == true {
                problem = .temperature
            } else if reading.units == 0 && !trend.points.isEmpty {
                problem = .missingWrites
            } else {
                trend.record(reading)
                problem = trend.waitingAfterReset ? .reset : nil
            }
        } else {
            problem = .missingWear
        }
        self.trend = trend
        plan = LimitPlan(capacityGB: capacityGB, wear: reading?.percent, history: history, trend: trend)
    }

    mutating func restartLearning() {
        guard problem == .reset else { return }
        trend.restartLearning()
        restarted = true
        problem = nil
    }

    func limits(_ years: Int, retaining current: Limits? = nil) -> Limits? {
        guard problem == nil else { return nil }
        let result = plan.suggestions(years: years, retaining: current)
        return result.count == Period.allCases.count ? result : nil
    }
}
