import SwiftUI

struct MixerView: View {
    let audio: AudioController
    let updater: Updater

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if updater.lastInstallFailed {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text("The last update couldn't be installed.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        updater.dismissInstallFailure()
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Dismiss")
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
                .padding([.horizontal, .top], 12)
            }

            if let release = updater.available {
                UpdateBanner(release: release, updater: updater)
                    .padding([.horizontal, .top], 12)
            }

            HStack(alignment: .firstTextBaseline) {
                Text("Sound").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(audio.outputName)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            if audio.tapError != nil {
                PermissionHint().padding(.horizontal, 12).padding(.bottom, 8)
            }

            if audio.apps.isEmpty {
                Text("No apps are playing sound")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 22)
            } else {
                ScrollView {
                    VStack(spacing: 12) {
                        ForEach(audio.apps) { app in
                            AppRow(app: app, audio: audio)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 420)
                .fixedSize(horizontal: false, vertical: true)
            }

            Divider().padding(.horizontal, 12)

            HStack {
                Text("Sound Mixer \(Updater.currentVersion)")
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 11))
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
        }
        .frame(width: 320)
    }
}

private struct AppRow: View {
    let app: AudioApp
    let audio: AudioController

    var body: some View {
        HStack(spacing: 10) {
            Button {
                audio.toggleMute(app)
            } label: {
                Image(nsImage: app.icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 30, height: 30)
                    .saturation(app.isMuted ? 0 : 1)
                    .opacity(app.isMuted ? 0.45 : 1)
                    .overlay(alignment: .bottomTrailing) {
                        if app.isMuted {
                            Image(systemName: "speaker.slash.fill")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 15, height: 15)
                                .background(Circle().fill(Color.red))
                                .offset(x: 3, y: 3)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(app.isMuted ? "Unmute \(app.name)" : "Mute \(app.name)")
            .accessibilityLabel(app.isMuted ? "Unmute \(app.name)" : "Mute \(app.name)")

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(app.name)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    if audio.routedUID(for: app) != nil {
                        Text(audio.outputName(for: app))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(app.isMuted ? "Muted" : "\(Int(app.volume))%")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                    OutputPicker(app: app, audio: audio)
                }
                VolumeSlider(value: app.volume, level: app.level, isMuted: app.isMuted) {
                    audio.setVolume($0, for: app)
                }
            }
        }
    }
}

/// Per-app output device menu. "System Output" follows whatever macOS is set to.
private struct OutputPicker: View {
    let app: AudioApp
    let audio: AudioController

    var body: some View {
        let routed = audio.routedUID(for: app) != nil
        Menu {
            Picker("Output", selection: Binding(
                get: { app.outputUID ?? "" },
                set: { audio.setOutput($0.isEmpty ? nil : $0, for: app) }
            )) {
                Text("System Output (\(audio.outputName))").tag("")
                Divider()
                ForEach(audio.outputDevices) { device in
                    Text(device.name).tag(device.id)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Image(systemName: routed ? "hifispeaker.fill" : "hifispeaker")
                .font(.system(size: 11))
                .foregroundStyle(routed ? Color.accentColor : Color.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Output for \(app.name): \(audio.outputName(for: app))")
        .accessibilityLabel("Output device for \(app.name)")
    }
}

private struct UpdateBanner: View {
    let release: Updater.Release
    let updater: Updater

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text("Update available").font(.system(size: 12, weight: .semibold))
                Group {
                    if case .failed(let message) = updater.state {
                        Text(message)
                    } else {
                        Text("Version \(release.version)")
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer()
            if updater.state == .installing {
                ProgressView().controlSize(.small)
            } else {
                Button("Later") { updater.dismiss() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Button("Update") { updater.install() }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
    }
}

private struct PermissionHint: View {
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text("Allow Sound Mixer under System Audio Recording to control app volume.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
                    NSWorkspace.shared.open(url)
                }
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
    }
}
