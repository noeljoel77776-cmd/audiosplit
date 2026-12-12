import AppKit
import Foundation

/// Chrome-side setup the app performs itself: native-messaging host registration and
/// locating the bundled extension for "Load unpacked".
enum ChromeIntegration {
    static let extensionID = "jgpejclaaefhdohigdfgplnhpblkofod"
    static let hostName = "com.audiosplit.engine"
    static let chromeBundleID = "com.google.Chrome"

    static var isChromeInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: chromeBundleID) != nil
    }

    static var hostManifestURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome/NativeMessagingHosts/\(hostName).json")
    }

    /// The handshake helper shipped inside the app bundle (falls back to the dev build location).
    static var bundledHostURL: URL? {
        let inBundle = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/audiosplit-nm-host")
        if FileManager.default.isExecutableFile(atPath: inBundle.path) { return inBundle }
        let sibling = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("audiosplit-nm-host")
        if let sibling, FileManager.default.isExecutableFile(atPath: sibling.path) { return sibling }
        return nil
    }

    /// Unpacked extension shipped in the app's Resources.
    static var bundledExtensionURL: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/chrome-extension")
        return FileManager.default.fileExists(atPath: url.appendingPathComponent("manifest.json").path) ? url : nil
    }

    enum HostStatus: Equatable { case installed, outdated, missing, helperMissing }

    static func hostStatus() -> HostStatus {
        guard let host = bundledHostURL else { return .helperMissing }
        guard let data = try? Data(contentsOf: hostManifestURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .missing }
        let pathOK = (json["path"] as? String) == host.path
        let originOK = (json["allowed_origins"] as? [String])?.contains("chrome-extension://\(extensionID)/") == true
        return pathOK && originOK ? .installed : .outdated
    }

    /// Writes Chrome's native-messaging manifest pointing at this app's helper.
    @discardableResult
    static func installHost() throws -> URL {
        guard let host = bundledHostURL else {
            throw NSError(domain: "AudioSplit", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "The Chrome helper is missing from the app bundle."])
        }
        let manifest: [String: Any] = [
            "name": hostName,
            "description": "AudioSplit engine handshake (local only)",
            "path": host.path,
            "type": "stdio",
            "allowed_origins": ["chrome-extension://\(extensionID)/"],
        ]
        try FileManager.default.createDirectory(at: hostManifestURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .withoutEscapingSlashes])
        try data.write(to: hostManifestURL, options: .atomic)
        return hostManifestURL
    }

    static func openExtensionsPage() {
        guard let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: chromeBundleID) else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = ["chrome://extensions"]
        NSWorkspace.shared.openApplication(at: chrome, configuration: config)
    }

    static func revealExtensionFolder() {
        if let url = bundledExtensionURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }
}
