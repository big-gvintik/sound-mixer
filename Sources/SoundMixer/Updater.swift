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
    /// Set when the relaunch script couldn't swap in the new version and reopened the old one.
    private(set) var lastInstallFailed = CommandLine.arguments.contains(installFailedFlag)

    @ObservationIgnored private var lastCheck: Date?
    @ObservationIgnored private var dismissedVersion: String?

    private static let installFailedFlag = "--update-install-failed"

    init() {
        Self.removeLeftoverStagingFolders()
    }

    func dismissInstallFailure() {
        lastInstallFailed = false
    }

    /// Staging folders survive if the app quits or crashes mid-update; remove them at launch.
    private static func removeLeftoverStagingFolders() {
        let parent = Bundle.main.bundleURL.deletingLastPathComponent()
        let items = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        for item in items where item.lastPathComponent.hasPrefix(".SoundMixerUpdate-") {
            try? FileManager.default.removeItem(at: item)
        }
    }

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
                do {
                    try Self.relaunch(installing: staged, over: bundleURL)
                } catch {
                    try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
                    throw error
                }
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
        // Compare the numeric core only ("1.2.3-beta" -> 1.2.3); prereleases are skipped earlier.
        func parts(_ version: String) -> [Int] {
            version.split(separator: "-").first.map { core in
                core.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
            } ?? []
        }
        let a = parts(lhs)
        let b = parts(rhs)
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

    /// What the release workflow signs: the version and the archive's SHA-256, so an older signed
    /// archive can't be replayed as a newer release. Must match scripts/update-signing.swift.
    nonisolated static func signedMessage(version: String, digest: Data) -> Data {
        Data("SoundMixer \(version)\n".utf8) + digest
    }

    /// Downloads the archive next to the installed app (same volume, so the final swap is a cheap
    /// rename), checks its Ed25519 signature, code signature, bundle ID and version, and unpacks it.
    /// Runs off the main actor.
    private nonisolated static func downloadAndVerify(_ release: Release, replacing bundleURL: URL) async throws -> URL {
        let fileManager = FileManager.default
        let workDir = bundleURL.deletingLastPathComponent()
            .appendingPathComponent(".SoundMixerUpdate-\(UUID().uuidString)")
        try fileManager.createDirectory(at: workDir, withIntermediateDirectories: true)
        do {
            let signatureFile = workDir.appendingPathComponent("update.sig")
            try await CappedDownload.fetch(release.signatureURL, to: signatureFile, maxBytes: 1024)
            guard let signatureText = try? String(contentsOf: signatureFile, encoding: .utf8),
                  let signature = Data(base64Encoded: signatureText.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let keyData = Data(base64Encoded: updatePublicKey),
                  let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData)
            else { throw UpdateError("The update has no valid signature") }

            let zip = workDir.appendingPathComponent("update.zip")
            try await CappedDownload.fetch(release.archiveURL, to: zip, maxBytes: maxArchiveBytes)
            let digest = try sha256(of: zip)
            guard publicKey.isValidSignature(signature, for: signedMessage(version: release.version, digest: digest)) else {
                throw UpdateError("The update's signature is invalid")
            }

            try await run("/usr/bin/ditto", ["-x", "-k", zip.path, workDir.path])
            guard let newApp = try fileManager.contentsOfDirectory(at: workDir, includingPropertiesForKeys: nil)
                .first(where: { $0.pathExtension == "app" })
            else { throw UpdateError("The update archive has no app inside") }
            try await run("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp.path])
            let bundle = Bundle(url: newApp)
            guard bundle?.bundleIdentifier == Bundle.main.bundleIdentifier,
                  bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == release.version
            else { throw UpdateError("The update doesn't match the release") }
            return newApp
        } catch {
            try? fileManager.removeItem(at: workDir)
            throw error
        }
    }

    private nonisolated static func sha256(of file: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize())
    }

    /// Waits for this process to quit, swaps the bundles (keeping the old one until the new one
    /// is in place), then relaunches.
    private static func relaunch(installing newApp: URL, over bundleURL: URL) throws {
        let script = """
        while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
        backup="$3.old-$$"
        installed=0
        if mv "$3" "$backup"; then
          if mv "$2" "$3"; then rm -rf "$backup"; installed=1; else mv "$backup" "$3"; fi
        fi
        rm -rf "$4"
        if [ "$installed" = 1 ]; then open "$3"; else open "$3" --args \(installFailedFlag); fi
        """
        let relauncher = Process()
        relauncher.executableURL = URL(fileURLWithPath: "/bin/sh")
        relauncher.arguments = [
            "-c", script, "sh",
            String(getpid()), newApp.path, bundleURL.path, newApp.deletingLastPathComponent().path,
        ]
        try relauncher.run()
    }

    /// Runs a tool without blocking a thread while it works.
    private nonisolated static func run(_ tool: String, _ arguments: [String]) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        guard status == 0 else {
            throw UpdateError("\(URL(fileURLWithPath: tool).lastPathComponent) failed (\(status))")
        }
    }
}

/// Downloads a file straight to disk, cancelling as soon as it grows past `maxBytes`.
private final class CappedDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct Failure: LocalizedError {
        let errorDescription: String?
    }

    private let destination: URL
    private let maxBytes: Int64
    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: Error?

    private init(destination: URL, maxBytes: Int) {
        self.destination = destination
        self.maxBytes = Int64(maxBytes)
    }

    static func fetch(_ url: URL, to destination: URL, maxBytes: Int) async throws {
        let download = CappedDownload(destination: destination, maxBytes: maxBytes)
        let session = URLSession(configuration: .ephemeral, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            download.continuation = continuation
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > maxBytes || totalBytesExpectedToWrite > maxBytes {
            failure = Failure(errorDescription: "The update is too large")
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let size = (try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200, size > 0, size <= maxBytes else {
            failure = Failure(errorDescription: "Couldn't download the update")
            return
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            failure = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = failure ?? error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
        continuation = nil
    }
}
