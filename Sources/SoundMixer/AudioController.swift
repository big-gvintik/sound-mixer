import AppKit
import CoreAudio
import Observation

@MainActor
@Observable
final class AudioApp: Identifiable {
    let id: String
    let name: String
    let icon: NSImage

    /// 0...100, where 100 means "as loud as the output device is set".
    var volume: Double
    var isMuted: Bool
    /// UID of the device this app plays to, or nil to follow the system output.
    var outputUID: String?
    /// Current output level in slider units (0...1), already scaled by the volume.
    var level: Double = 0

    @ObservationIgnored var processes: [AudioObjectID] = []
    @ObservationIgnored var tap: ProcessTap?
    /// Inputs and time of the last tap that failed to start, so it is retried with a backoff
    /// instead of every second.
    @ObservationIgnored var lastTapFailure: (key: String, date: Date)?
    @ObservationIgnored let control: TapControl

    init(identity: AppResolver.Identity, volume: Double, isMuted: Bool, outputUID: String?) {
        id = identity.id
        name = identity.name
        icon = AppResolver.icon(for: identity)
        self.volume = volume
        self.isMuted = isMuted
        self.outputUID = outputUID
        control = TapControl(gain: 1)
        control.gain = gain
    }

    /// Perceptual (squared) curve so the slider feels even across its range.
    var gain: Float { isMuted ? 0 : Float((volume / 100) * (volume / 100)) }

}

@MainActor
@Observable
final class AudioController {
    private(set) var apps: [AudioApp] = []
    private(set) var outputName = ""
    private(set) var outputDevices: [AudioSystem.OutputDevice] = []
    private(set) var tapError: String?

    @ObservationIgnored private var outputUID: String?
    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private var identities: [pid_t: AppResolver.Identity] = [:]
    @ObservationIgnored private var settings = AppSettingsStore()
    @ObservationIgnored private var pendingSave: DispatchWorkItem?
    @ObservationIgnored private var refreshTimer: Timer?
    @ObservationIgnored private var meterTimer: Timer?
    @ObservationIgnored private var isAsleep = false
    private static let tapRetryInterval: TimeInterval = 5

    init() {
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        observeSystemChanges()
    }

    /// A muted (playthrough) tap silences the app unless its IO proc keeps running, so every
    /// tap is rebuilt as soon as the output device changes or disappears, and dropped during sleep.
    private func observeSystemChanges() {
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            // refresh() rebuilds taps only if the default output device actually changed, so our own
            // aggregate devices showing up in the device list don't cause a rebuild loop.
            AudioObjectAddPropertyListenerBlock(.system, &address, .main) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isAsleep = true
                self?.apps.forEach { $0.tap = nil }
            }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isAsleep = false
                self?.rebuildTaps()
            }
        }
    }

    /// After wake: taps were dropped before sleep, so re-read the output and rebuild them.
    private func rebuildTaps() {
        outputUID = nil
        refresh()
    }

    // MARK: - User actions

    func setVolume(_ volume: Double, for app: AudioApp) {
        app.volume = min(max(volume.rounded(), 0), 100)
        apply(app)
    }

    func toggleMute(_ app: AudioApp) {
        app.isMuted.toggle()
        apply(app)
    }

    /// Pass nil to follow the system output device again.
    func setOutput(_ uid: String?, for app: AudioApp) {
        app.outputUID = uid
        apply(app)
    }

    /// Name of the device the app actually plays to.
    func outputName(for app: AudioApp) -> String {
        guard let uid = routedUID(for: app) else { return outputName }
        return outputDevices.first { $0.id == uid }?.name ?? outputName
    }

    /// The app's chosen device if it is still connected; nil means the system output.
    func routedUID(for app: AudioApp) -> String? {
        guard let uid = app.outputUID, uid != outputUID, outputDevices.contains(where: { $0.id == uid }) else {
            return nil
        }
        return uid
    }

    /// Level meters only run while the popover is on screen.
    func setVisible(_ visible: Bool) {
        isVisible = visible
        meterTimer?.invalidate()
        meterTimer = nil
        if visible {
            refresh()
            meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateLevels() }
            }
        } else {
            apps.forEach { $0.level = 0 }
        }
        apps.forEach(reconcileTap)
    }

    // MARK: - State

    private func apply(_ app: AudioApp) {
        app.control.gain = app.gain
        if settings.update(AppSettings(volume: app.volume, isMuted: app.isMuted, outputUID: app.outputUID), for: app.id) {
            scheduleSave()
        }
        reconcileTap(app)
    }

    /// Slider drags change the volume many times a second, so writes are batched.
    private func scheduleSave() {
        pendingSave?.cancel()
        let save = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.saveNow() }
        }
        pendingSave = save
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: save)
    }

    func saveNow() {
        pendingSave?.cancel()
        pendingSave = nil
        settings.persist()
    }

    private func refresh() {
        let device = AudioSystem.defaultOutputDevice
        let uid = AudioSystem.deviceUID(device)
        outputName = AudioSystem.deviceName(device) ?? ""
        let devices = AudioSystem.outputDevices
        if devices != outputDevices {
            outputDevices = devices
        }
        // Taps on the old device are swapped out by reconcileTap (new one first), so a muted
        // app never plays unattenuated while the output changes.
        outputUID = uid

        var groups: [String: (identity: AppResolver.Identity, processes: [AudioObjectID], active: Bool)] = [:]
        var livePIDs = Set<pid_t>()
        let ownPID = getpid()
        for object in AudioSystem.processObjects {
            let info = AudioProcessInfo(objectID: object)
            guard info.pid > 0, info.pid != ownPID else { continue }
            livePIDs.insert(info.pid)
            let identity = identities[info.pid] ?? AppResolver.identity(for: info)
            identities[info.pid] = identity
            var group = groups[identity.id] ?? (identity, [], false)
            group.processes.append(object)
            group.active = group.active || info.isRunningOutput
            groups[identity.id] = group
        }
        identities = identities.filter { livePIDs.contains($0.key) }

        let existing = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0) })
        var next: [AudioApp] = []
        for (id, group) in groups {
            // An app appears once it plays sound and stays while it is running.
            if let app = existing[id] {
                next.append(app)
            } else if group.active || settings[id] != nil {
                // Apps with saved settings are listed (and tapped) as soon as they open an audio
                // connection, so a muted or turned-down app is never heard at full volume first.
                let saved = settings[id]
                next.append(AudioApp(
                    identity: group.identity,
                    volume: saved?.volume ?? 100,
                    isMuted: saved?.isMuted ?? false,
                    outputUID: saved?.outputUID
                ))
            } else {
                continue
            }
            let app = next[next.count - 1]
            let processes = group.processes.sorted()
            if app.processes != processes {
                app.processes = processes
            }
        }
        for app in apps where groups[app.id] == nil {
            app.tap = nil
        }

        next.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if next.map(\.id) != apps.map(\.id) {
            apps = next
        }
        apps.forEach(reconcileTap)
    }

    private func reconcileTap(_ app: AudioApp) {
        // Untouched apps keep their original audio path; only changed or re-routed ones are played through.
        let routed = routedUID(for: app)
        let needsPlaythrough = app.isMuted || app.volume < 100 || routed != nil
        let wanted: ProcessTap.Mode? = needsPlaythrough ? .playthrough : (isVisible ? .meter : nil)
        guard !isAsleep, let defaultUID = outputUID, let wanted, !app.processes.isEmpty else {
            app.tap = nil
            return
        }
        let target = routed ?? defaultUID
        if let tap = app.tap, tap.mode == wanted, tap.processes == app.processes, tap.outputUID == target {
            return
        }
        let key = "\(wanted)|\(app.processes)|\(target)"
        if let failure = app.lastTapFailure, failure.key == key,
           Date().timeIntervalSince(failure.date) < Self.tapRetryInterval {
            return
        }
        // Build the replacement before dropping the old tap, so a muted app never briefly plays
        // at full volume; silence the old playthrough meanwhile so the app isn't heard twice.
        let previous = app.tap
        if previous?.mode == .playthrough { previous?.silence() }
        do {
            app.tap = try ProcessTap(processes: app.processes, outputUID: target, mode: wanted, control: app.control)
            app.lastTapFailure = nil
            tapError = nil
        } catch {
            app.lastTapFailure = (key, Date())
            previous?.resume()
            // A tap of the same mode still covers the processes it was built for, which beats
            // dropping it (that would unmute them); a tap of another mode is wrong, so drop it.
            if app.tap?.mode != wanted {
                app.tap = nil
            }
            tapError = String(describing: error)
        }
    }

    private func updateLevels() {
        for app in apps {
            let peak = Double(min(app.control.takePeak(), 1))
            let target = peak.squareRoot() // back to slider units (inverse of the gain curve)
            var level = max(target, app.level * 0.82)
            if level < 0.01 { level = 0 }
            if abs(level - app.level) > 0.003 || (level == 0 && app.level != 0) {
                app.level = level
            }
        }
    }
}
