import Accelerate
import CoreAudio
import Foundation

/// Shared between the main thread and the real-time IO thread.
/// Plain aligned Float stores are atomic on arm64, which is all we need here.
final class TapControl {
    private let storage = UnsafeMutablePointer<Float>.allocate(capacity: 2)

    init(gain: Float) {
        storage[0] = gain
        storage[1] = 0
    }

    deinit { storage.deallocate() }

    var gain: Float {
        get { storage[0] }
        set { storage[0] = newValue }
    }

    /// Highest absolute sample seen since the last `takePeak()`.
    func recordPeak(_ value: Float) {
        if value > storage[1] { storage[1] = value }
    }

    func takePeak() -> Float {
        let value = storage[1]
        storage[1] = 0
        return value
    }
}

/// Captures the audio of a set of processes with a Core Audio process tap (macOS 14.2+).
///
/// - `.meter` keeps the original audio untouched and only measures its level.
/// - `.playthrough` mutes the original audio and plays the tapped signal back
///   to the output device with `control.gain` applied.
final class ProcessTap {
    enum Mode { case meter, playthrough }

    /// Lets device listings skip the aggregate devices created here.
    static let aggregateUIDPrefix = "SoundMixerTap-"

    let mode: Mode
    let processes: [AudioObjectID]
    let outputUID: String
    let control: TapControl

    /// Per-tap output switch (shared `control` is per-app): lets an outgoing tap go silent
    /// while its replacement starts, so the two never play the app at the same time.
    private let mix = TapControl(gain: 1)

    private var tapID = AudioObjectID.unknown
    private var aggregateID = AudioObjectID.unknown
    private var ioProcID: AudioDeviceIOProcID?

    init(processes: [AudioObjectID], outputUID: String, mode: Mode, control: TapControl) throws {
        self.processes = processes
        self.outputUID = outputUID
        self.mode = mode
        self.control = control
        do {
            try start()
        } catch {
            stop()
            throw error
        }
    }

    deinit { stop() }

    /// Outputs silence (the app stays muted by the tap) until `resume()`.
    func silence() { mix.gain = 0 }
    func resume() { mix.gain = 1 }

    private func start() throws {
        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.uuid = UUID()
        description.name = "Sound Mixer"
        description.isPrivate = true
        description.muteBehavior = mode == .playthrough ? .mutedWhenTapped : .unmuted

        try check(AudioHardwareCreateProcessTap(description, &tapID), "Creating process tap")

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Sound Mixer Tap",
            kAudioAggregateDeviceUIDKey: Self.aggregateUIDPrefix + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        try check(
            AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID),
            "Creating aggregate device"
        )

        let control = control
        let mix = mix
        let playthrough = mode == .playthrough
        try check(
            // A nil queue runs the block directly on the HAL's real-time IO thread; render() is
            // allocation- and lock-free, and a GCD hop would add latency and risk dropouts.
            AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil) { _, input, _, output, _ in
                ProcessTap.render(input: input, output: output, control: control, mix: mix, playthrough: playthrough)
            },
            "Creating IO proc"
        )
        try check(AudioDeviceStart(aggregateID, ioProcID), "Starting aggregate device")
    }

    private func stop() {
        if aggregateID != .unknown {
            if let ioProcID {
                AudioDeviceStop(aggregateID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = .unknown
            ioProcID = nil
        }
        if tapID != .unknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = .unknown
        }
    }

    // MARK: - Real-time rendering (no allocations, no locks)

    private static func render(
        input: UnsafePointer<AudioBufferList>,
        output: UnsafeMutablePointer<AudioBufferList>,
        control: TapControl,
        mix: TapControl,
        playthrough: Bool
    ) {
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let gain = control.gain * mix.gain

        var peak: Float = 0
        var inputChannels = 0
        for buffer in inputs {
            guard let data = buffer.mData, buffer.mDataByteSize > 0 else { continue }
            var bufferPeak: Float = 0
            let count = vDSP_Length(Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
            vDSP_maxmgv(data.assumingMemoryBound(to: Float.self), 1, &bufferPeak, count)
            peak = max(peak, bufferPeak)
            inputChannels += Int(buffer.mNumberChannels)
        }
        control.recordPeak(peak * gain)

        guard playthrough else { return }

        // Start from silence so missing input or short buffers never replay stale samples.
        let outputs = UnsafeMutableAudioBufferListPointer(output)
        for buffer in outputs {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        guard inputChannels > 0 else { return }

        var outputChannel = 0
        for outBuffer in outputs {
            guard let outData = outBuffer.mData else { continue }
            let outChannels = max(Int(outBuffer.mNumberChannels), 1)
            let outFrames = Int(outBuffer.mDataByteSize) / MemoryLayout<Float>.size / outChannels
            let outSamples = outData.assumingMemoryBound(to: Float.self)

            for channel in 0..<outChannels {
                defer { outputChannel += 1 }
                guard let source = channelPointer(inputs, channel: outputChannel % inputChannels) else { continue }
                var scale = gain
                let frames = min(outFrames, source.frames)
                vDSP_vsmul(
                    source.pointer, vDSP_Stride(source.stride), &scale,
                    outSamples + channel, vDSP_Stride(outChannels),
                    vDSP_Length(frames)
                )
            }
        }
    }

    private static func channelPointer(
        _ buffers: UnsafeMutableAudioBufferListPointer,
        channel: Int
    ) -> (pointer: UnsafeMutablePointer<Float>, stride: Int, frames: Int)? {
        var remaining = channel
        for buffer in buffers {
            let channels = Int(buffer.mNumberChannels)
            if remaining < channels {
                guard let data = buffer.mData, channels > 0 else { return nil }
                let frames = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size / channels
                return (data.assumingMemoryBound(to: Float.self) + remaining, channels, frames)
            }
            remaining -= channels
        }
        return nil
    }
}
