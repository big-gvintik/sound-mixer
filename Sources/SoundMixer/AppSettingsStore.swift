import Foundation

/// Per-app volume, mute and output choice, saved in UserDefaults so they survive
/// restarts and updates (the bundle identifier, and so the defaults domain, never changes).
struct AppSettings: Codable, Equatable {
    var volume: Double = 100
    var isMuted = false
    var outputUID: String?

    var isDefault: Bool { self == AppSettings() }
}

struct AppSettingsStore {
    private static let key = "appSettings"
    private let defaults: UserDefaults
    private(set) var all: [String: AppSettings]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        all = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([String: AppSettings].self, from: $0) } ?? [:]
    }

    subscript(appID: String) -> AppSettings? { all[appID] }

    /// Updates the settings in memory, forgetting apps that are back to the defaults.
    /// Returns whether anything changed; call `persist()` to write them out.
    mutating func update(_ settings: AppSettings, for appID: String) -> Bool {
        let stored = settings.isDefault ? nil : settings
        guard all[appID] != stored else { return false }
        all[appID] = stored
        return true
    }

    func persist() {
        if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
