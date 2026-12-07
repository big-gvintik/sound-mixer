import AppKit
import Darwin

/// Maps an audio-producing process (often a helper such as "Google Chrome Helper"
/// or Safari's WebContent) to the user-facing app it belongs to.
enum AppResolver {
    struct Identity: Hashable {
        let id: String
        let name: String
        let bundleURL: URL?
    }

    private typealias ResponsiblePIDFunction = @convention(c) (pid_t) -> pid_t

    /// `responsibility_get_pid_responsible_for_pid` is the same lookup Activity Monitor
    /// uses to group helper processes under their app.
    private static let responsiblePID: ResponsiblePIDFunction? = {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let symbol = dlsym(rtldDefault, "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: ResponsiblePIDFunction.self)
    }()

    /// macOS plays alerts and UI sounds through this daemon; show it under a friendly name.
    private static let systemSoundsIdentity = Identity(
        id: "system-sound",
        name: "System sound",
        bundleURL: URL(fileURLWithPath: "/System/Applications/System Settings.app")
    )

    static func identity(for process: AudioProcessInfo) -> Identity {
        if process.bundleID?.lowercased().contains("systemsoundserver") == true
            || processName(process.pid) == "systemsoundserverd" {
            return systemSoundsIdentity
        }
        if let app = owningApp(of: process) {
            let id = app.bundleIdentifier ?? "pid:\(app.processIdentifier)"
            let name = app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? id
            return Identity(id: id, name: name, bundleURL: app.bundleURL)
        }
        let name = processName(process.pid) ?? process.bundleID ?? "PID \(process.pid)"
        return Identity(id: process.bundleID ?? "pid:\(process.pid)", name: name, bundleURL: nil)
    }

    static func icon(for identity: Identity) -> NSImage {
        if let url = identity.bundleURL {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil) ?? NSImage()
    }

    private static func owningApp(of process: AudioProcessInfo) -> NSRunningApplication? {
        let own = NSRunningApplication(processIdentifier: process.pid)
        if let own, own.activationPolicy == .regular { return own }

        if let responsiblePID,
           case let parent = responsiblePID(process.pid),
           parent > 0, parent != process.pid,
           let app = NSRunningApplication(processIdentifier: parent),
           app.bundleURL != nil {
            return app
        }

        // Fallback: "com.google.Chrome.helper" belongs to "com.google.Chrome".
        if let bundleID = process.bundleID {
            let match = NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }
                .compactMap { app -> (NSRunningApplication, Int)? in
                    guard let id = app.bundleIdentifier, bundleID.hasPrefix(id + ".") else { return nil }
                    return (app, id.count)
                }
                .max { $0.1 < $1.1 }
            if let match { return match.0 }
        }
        return own
    }

    private static func processName(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}
