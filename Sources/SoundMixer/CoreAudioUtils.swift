import CoreAudio
import Foundation

struct CoreAudioError: Error, CustomStringConvertible {
    let status: OSStatus
    let context: String
    var description: String { "\(context) failed (OSStatus \(status))" }
}

func check(_ status: OSStatus, _ context: String) throws {
    guard status == noErr else { throw CoreAudioError(status: status, context: context) }
}

extension AudioObjectID {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let unknown = AudioObjectID(kAudioObjectUnknown)

    private func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    func read<T>(_ selector: AudioObjectPropertySelector, default value: T) -> T {
        var addr = address(selector)
        var result = value
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &result) {
            AudioObjectGetPropertyData(self, &addr, 0, nil, &size, $0)
        }
        return status == noErr ? result : value
    }

    func readString(_ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(self, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    func readObjectList(_ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var addr = address(selector)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [AudioObjectID](repeating: .unknown, count: Int(size) / MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyData(self, &addr, 0, nil, &size, &list) == noErr else { return [] }
        return list
    }
}

enum AudioSystem {
    static var defaultOutputDevice: AudioObjectID {
        AudioObjectID.system.read(kAudioHardwarePropertyDefaultOutputDevice, default: .unknown)
    }

    static func deviceUID(_ device: AudioObjectID) -> String? {
        device.readString(kAudioDevicePropertyDeviceUID)
    }

    static func deviceName(_ device: AudioObjectID) -> String? {
        device.readString(kAudioObjectPropertyName)
    }

    struct OutputDevice: Identifiable, Hashable {
        let id: String // device UID
        let name: String
    }

    /// Devices that can play sound, excluding the private aggregate devices this app creates.
    static var outputDevices: [OutputDevice] {
        AudioObjectID.system.readObjectList(kAudioHardwarePropertyDevices).compactMap { device in
            guard hasOutputStreams(device),
                  let uid = deviceUID(device), !uid.hasPrefix(ProcessTap.aggregateUIDPrefix),
                  let name = deviceName(device)
            else { return nil }
            return OutputDevice(id: uid, name: name)
        }
    }

    private static func hasOutputStreams(_ device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr && size > 0
    }

    /// Core Audio process objects for every process that has opened an audio connection.
    static var processObjects: [AudioObjectID] {
        AudioObjectID.system.readObjectList(kAudioHardwarePropertyProcessObjectList)
    }
}

struct AudioProcessInfo {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String?
    let isRunningOutput: Bool

    init(objectID: AudioObjectID) {
        self.objectID = objectID
        pid = objectID.read(kAudioProcessPropertyPID, default: pid_t(-1))
        bundleID = objectID.readString(kAudioProcessPropertyBundleID)
        isRunningOutput = objectID.read(kAudioProcessPropertyIsRunningOutput, default: UInt32(0)) != 0
    }
}
