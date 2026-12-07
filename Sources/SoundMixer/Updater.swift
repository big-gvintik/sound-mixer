import AppKit
import CryptoKit
import Observation

/// Checks GitHub Releases for a newer build and replaces the running app in place.
@MainActor
@Observable
final class Updater {
    struct Release: Equatable, Sendable {
        let version: String
        let archiveURL: URL
        let signatureURL: URL
        let pageURL: URL
    }

    enum State: Equatable {
        case idle
        case installing
        case failed(String)
    }

    static let repository = "big-gvintik/sound-mixer"
    private static let checkInterval: TimeInterval = 60 * 60
    private static let downloadPrefix = "https://github.com/\(repository)/releases/download/"
    private nonisolated static let maxArchiveBytes = 200 * 1024 * 1024

    /// Ed25519 public key for update archives (see scripts/update-signing.swift).
    /// The release workflow signs SHA-256(zip) with the matching private key (UPDATE_SIGNING_KEY secret).
    nonisolated static let updatePublicKey = "5fGfFeXyJN3f8up1DevfRcbzPs+keRWJ/4VJ0g8adu8="

    private(set) var available: Release?
    private(set) var state: State = .idle

    @ObservationIgnored private var lastCheck: Date?
    @ObservationIgnored private var dismissedVersion: String?

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    /// Asset names produced by `scripts/package.sh` and `.github/workflows/release.yml`.
    static func archiveName(for version: String) -> String { "SoundMixer-\(version)-macos-arm64.zip" }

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
                let bundleURL = Bundle.main.bundleURL
                guard bundleURL.pathExtension == "app",
                      FileManager.default.isWritableFile(atPath: bundleURL.deletingLastPathComponent().path)
                else {
                    // Can't replace ourselves (e.g. running from a read-only location): let the user do it.
                    NSWorkspace.shared.open(release.pageURL)
                    throw UpdateError("Opened the download page instead")
                }
                let staged = try await Self.downloadAndVerify(release, replacing: bundleURL)
                try Self.relaunch(installing: staged, over: bundleURL)
                NSApp.terminate(nil)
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
        let archiveName = Self.archiveName(for: version)
        func asset(_ name: String) -> URL? {
            release.assets
                .first { $0.name == name }
                .map(\.browser_download_url)
                .flatMap { $0.absoluteString.hasPrefix(Self.downloadPrefix) ? $0 : nil }
        }
        guard Self.isVersion(version, newerThan: Self.currentVersion),
              version != dismissedVersion,
              let archive = asset(archiveName),
              let signature = asset(archiveName + ".sig")
        else { return }

        available = Release(version: version, archiveURL: archive, signatureURL: signature, pageURL: release.html_url)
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
        init(_ message: String) { errorDescription = message }
    }

    /// Streams the archive to disk next to the installed app (same volume, so the final swap is a
    /// cheap rename), checks its Ed25519 signature and code signature, and unpacks it.
    /// Runs off the main actor.
    private nonisolated static func downloadAndVerify(_ release: Release, replacing bundleURL: URL) async throws -> URL {
        var signatureText = Data()
        _ = try await stream(release.signatureURL, maxBytes: 1024) { signatureText.append($0) }
        guard let signature = Data(base64Encoded: String(decoding: signatureText, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)),
              let keyData = Data(base64Encoded: updatePublicKey),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData)
        else { throw UpdateError("The update has no valid signature") }

        let fileManager = FileManager.default
        let workDir = bundleURL.deletingLastPathComponent()
            .appendingPathComponent(".SoundMixerUpdate-\(UUID().uuidString)")
        try fileManager.createDirectory(at: workDir, withIntermediateDirectories: true)
        do {
            let zip = workDir.appendingPathComponent("update.zip")
            fileManager.createFile(atPath: zip.path, contents: nil)
            let handle = try FileHandle(forWritingTo: zip)
            defer { try? handle.close() }
            var hasher = SHA256()
            try await stream(release.archiveURL, maxBytes: maxArchiveBytes) { chunk in
                hasher.update(data: chunk)
                try handle.write(contentsOf: chunk)
            }
            guard publicKey.isValidSignature(signature, for: Data(hasher.finalize())) else {
                throw UpdateError("The update's signature is invalid")
            }

            try run("/usr/bin/ditto", ["-x", "-k", zip.path, workDir.path])
            guard let newApp = try fileManager.contentsOfDirectory(at: workDir, includingPropertiesForKeys: nil)
                .first(where: { $0.pathExtension == "app" })
            else { throw UpdateError("The update archive has no app inside") }
            try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp.path])
            guard Bundle(url: newApp)?.bundleIdentifier == Bundle.main.bundleIdentifier else {
                throw UpdateError("The update is a different app")
            }
            return newApp
        } catch {
            try? fileManager.removeItem(at: workDir)
            throw error
        }
    }

    /// Downloads `url` in 64 KB chunks, failing as soon as the body exceeds `maxBytes`,
    /// so nothing larger than one chunk is ever held in memory.
    private nonisolated static func stream(
        _ url: URL,
        maxBytes: Int,
        _ consume: (Data) throws -> Void
    ) async throws {
        let (bytes, response) = try await URLSession.shared.bytes(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= maxBytes else {
            throw UpdateError("Couldn't download the update")
        }
        let chunkSize = 64 * 1024
        var chunk = Data(capacity: chunkSize)
        var total = 0
        for try await byte in bytes {
            chunk.append(byte)
            if chunk.count == chunkSize {
                total += chunk.count
                guard total <= maxBytes else { throw UpdateError("The update is too large") }
                try consume(chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        total += chunk.count
        guard total > 0, total <= maxBytes else { throw UpdateError("Couldn't download the update") }
        if !chunk.isEmpty { try consume(chunk) }
    }

    /// Waits for this process to quit, swaps the bundles (keeping the old one until the new one
    /// is in place), then relaunches.
    private static func relaunch(installing newApp: URL, over bundleURL: URL) throws {
        let script = """
        while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
        backup="$3.old-$$"
        if mv "$3" "$backup"; then
          if mv "$2" "$3"; then rm -rf "$backup"; else mv "$backup" "$3"; fi
        fi
        rm -rf "$4"
        open "$3"
        """
        let relauncher = Process()
        relauncher.executableURL = URL(fileURLWithPath: "/bin/sh")
        relauncher.arguments = [
            "-c", script, "sh",
            String(getpid()), newApp.path, bundleURL.path, newApp.deletingLastPathComponent().path,
        ]
        try relauncher.run()
    }

    private nonisolated static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError("\(URL(fileURLWithPath: tool).lastPathComponent) failed (\(process.terminationStatus))")
        }
    }
}
