import Foundation

struct LimitProfile: Codable, Equatable {
    var fixed: Limits = defaultLimits
    var years: Int = LimitPlan.defaultYears
    var automatic: Limits?
    var trend = WearTrend()
    var lastRaise: Int?
    var lastRecalculated: Int?
    var active: Limits { automatic ?? fixed }

    // Apply cuts immediately. The first explicit choice sets the starting
    // limits; later automatic raises are bounded even across app restarts.
    mutating func adjust(to proposed: Limits, busy: Bool, at now: Int) {
        guard let current = automatic else { return }
        let canRaise = !busy && (lastRaise.map { $0 <= now - Period.week.rawValue } ?? true)
        var next = current
        for (period, value) in current {
            guard let goal = proposed[period] else { continue }
            // A 0.001 GB step would pin every threshold below 0.010 GB forever.
            let scale = value < 0.01 ? 100_000.0 : 1_000.0
            let ceiling = canRaise ? floor(value * scale * 1.1) / scale : value
            let limit = min(goal, max(value, ceiling))
            if limit > value { lastRaise = now }
            next[period] = limit
        }
        automatic = next
    }
}

struct Storage {
    let folder: URL
    let preferences: UserDefaults?

    init(folder: URL = URL.applicationSupportDirectory.appending(path: "SSDAlerts"),
         preferences: UserDefaults? = .standard) {
        self.folder = folder
        self.preferences = preferences
    }

    private func url(_ id: String) -> URL {
        folder.appendingPathComponent(id + ".history")
    }

    func load(_ id: String) throws -> History {
        let file = url(id)
        guard FileManager.default.fileExists(atPath: file.path) else { return History() }
        let data = try NSData(contentsOf: file, options: []).decompressed(using: .lzfse)
        return try JSONDecoder().decode(History.self, from: data as Data)
    }

    func save(_ history: History, for id: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(history) as NSData
        try data.compressed(using: .lzfse).write(to: url(id), options: .atomic)
    }

    func profile(_ id: String) -> LimitProfile {
        if let data = preferences?.data(forKey: "profile." + id),
           var saved = try? JSONDecoder().decode(LimitProfile.self, from: data) {
            if !saved.trend.valid { saved.trend = WearTrend() }
            saved.fixed = saved.fixed.filter { $0.value > 0 && $0.value.isFinite }
            if !LimitPlan.years.contains(saved.years) {
                saved.years = LimitPlan.defaultYears
                saved.automatic = nil
            }
            if let limits = saved.automatic,
               limits.count != Period.allCases.count || limits.values.contains(where: { !$0.isFinite || $0 <= 0 }) {
                saved.automatic = nil
            }
            return saved
        }
        // Old installations (including explicitly empty dictionaries) stay fixed.
        var result = LimitProfile()
        if let data = preferences?.data(forKey: "limits." + id),
           let limits = try? JSONDecoder().decode(Limits.self, from: data) {
            result.fixed = limits.filter { $0.value > 0 && $0.value.isFinite }
        }
        if let years = preferences?.integer(forKey: "years." + id), LimitPlan.years.contains(years) {
            result.years = years
        }
        return result
    }

    func save(_ profile: LimitProfile, for id: String) {
        if let data = try? JSONEncoder().encode(profile) {
            preferences?.set(data, forKey: "profile." + id)
        }
    }
}
