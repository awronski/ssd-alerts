import Foundation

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

    func limits(_ id: String) -> Limits {
        guard let data = preferences?.data(forKey: "limits." + id),
              let limits = try? JSONDecoder().decode(Limits.self, from: data) else { return defaultLimits }
        return limits.filter { $0.value > 0 && $0.value.isFinite }
    }

    func save(_ limits: Limits, for id: String) {
        preferences?.set(try? JSONEncoder().encode(limits), forKey: "limits." + id)
    }
}
