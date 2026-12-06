import CoreAudio
import Foundation

struct DriverClient {
    static let uid = "com.wristmic.audio.input"
    static let deviceName = "WristMicMac"
    private static let audioSelector: AudioObjectPropertySelector = 0x776D7063 // wmpc

    private(set) var device: AudioDeviceID = kAudioObjectUnknown

    var available: Bool { device != kAudioObjectUnknown }

    mutating func refresh() {
        var address = Self.address(kAudioHardwarePropertyTranslateUIDToDevice)
        var uid: CFString = Self.uid as CFString
        var device: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &uid) { qualifier in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), qualifier, &size, &device)
        }
        var bridge = Self.address(Self.audioSelector)
        self.device = status == noErr && device != kAudioObjectUnknown && AudioObjectHasProperty(device, &bridge)
            ? device : kAudioObjectUnknown
    }

    var isDefault: Bool {
        guard available else { return false }
        var address = Self.address(kAudioHardwarePropertyDefaultInputDevice)
        var current: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &current) == noErr
            && current == device
    }

    func makeDefault() -> Bool {
        guard available else { return false }
        var address = Self.address(kAudioHardwarePropertyDefaultInputDevice)
        var target = device
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &target) == noErr
    }

    @discardableResult
    func send(_ data: Data) -> Bool {
        guard available else { return false }
        var address = Self.address(Self.audioSelector)
        var value: CFData = data as CFData
        return withUnsafePointer(to: &value) { pointer in
            AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<CFData>.size), pointer)
        } == noErr
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
}
