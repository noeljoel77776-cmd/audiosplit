import Foundation

/// User settings, persisted in UserDefaults.
struct Preferences: Codable, Equatable {
    var startEngineAutomatically = true
    var rememberRouting = true
    /// Device for new tabs that have no remembered route and no choice from the popup. nil = leave silent.
    var defaultDeviceUID: String?
    var latencyMs = 60
    /// Site (host) → device UID, learned from the user's routing choices.
    var siteRoutes: [String: String] = [:]

    private static let key = "AudioSplit.preferences.v1"

    static func load() -> Preferences {
        guard let data = UserDefaults.standard.data(forKey: key),
              let p = try? JSONDecoder().decode(Preferences.self, from: data) else { return Preferences() }
        return p
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    static func site(of url: String) -> String? {
        guard let host = URL(string: url)?.host?.lowercased(), !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}
