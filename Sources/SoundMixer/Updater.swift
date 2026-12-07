import AppKit
import Observation

/// Checks GitHub Releases for a newer build and replaces the running app in place.
@MainActor
@Observable
final class Updater {
    struct Release: Equatable {
        let version: String
        let archiveURL: URL
        let pageURL: URL
    }

    enum State: Equatable {
        case idle
        case installing
        case failed(String)
    }

    static let repository = "big-gvintik/sound-mixer"
    private static let checkInterval: TimeInterval = 60 * 60

    private(set) var available: Release?
    private(set) var state: State = .idle

    @ObservationIgnored private var lastCheck: Date?
    @ObservationIgnored private var dismissedVersion: String?

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    /// Called every time the popover is opened from the menu bar (throttled to once an hour).
    func checkIfNeeded() {
        if let lastCheck, Date().timeIntervalSince(lastCheck) < Self.checkInterval { return }
        lastCheck = Date()
        Task { await check() }
    }

    func dismiss() {
        dismissedVersion = available?.version
        available = nil
        state = .idle
    }

    func install() {
        guard let release = available, state != .installing else { return }
        state = .installing
        Task {
            do {
                try await Self.download(release)
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: - Checking

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }
        let tag_name: String
        let html_url: URL
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    private func check() async {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repository)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let release = try? JSONDecoder().decode(GitHubRelease.self, from: data),
              !release.draft, !release.prerelease
        else { return }

        let version = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
        guard Self.isVersion(version, newerThan: Self.currentVersion),
              version != dismissedVersion,
              let asset = release.assets.first(where: { $0.name.hasSuffix(".zip") })
        else { return }

        available = Release(version: version, archiveURL: asset.browser_download_url, pageURL: release.html_url)
    }

    static func isVersion(_ lhs: String, newerThan rhs: String) -> Bool {
        let a = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let b = rhs.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: - Installing

    private struct UpdateError: LocalizedError {
        let errorDescription: String?
    }

    private static func download(_ release: Release) async throws {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app",
              FileManager.default.isWritableFile(atPath: bundleURL.deletingLastPathComponent().path)
        else {
            // Can't replace ourselves (e.g. running from a read-only location): let the user do it.
            NSWorkspace.shared.open(release.pageURL)
            throw UpdateError(errorDescription: "Opened the download page instead")
        }

        let (archive, _) = try await URLSession.shared.download(from: release.archiveURL)
        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("SoundMixerUpdate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        try run("/usr/bin/ditto", ["-x", "-k", archive.path, workDir.path])

        guard let newApp = try FileManager.default.contentsOfDirectory(at: workDir, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "app" })
        else { throw UpdateError(errorDescription: "The update archive has no app inside") }

        // Wait for this process to quit, swap the bundles, then relaunch.
        let script = """
        while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
        rm -rf "$3" && mv "$2" "$3"
        xattr -dr com.apple.quarantine "$3" 2>/dev/null
        open "$3"
        """
        let relauncher = Process()
        relauncher.executableURL = URL(fileURLWithPath: "/bin/sh")
        relauncher.arguments = ["-c", script, "sh", String(getpid()), newApp.path, bundleURL.path]
        try relauncher.run()
        NSApp.terminate(nil)
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError(errorDescription: "\(tool) exited with \(process.terminationStatus)")
        }
    }
}
