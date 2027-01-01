import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import IOKit

/// Resolve once per capture, before installing the tap. Never modify system input/output settings.
public struct MicrophoneRoute {
    public enum Failure: LocalizedError, Equatable {
        case disconnected, selectionFailed, lidClosed, channelUnavailable, converter
        public var errorDescription: String? {
            switch self {
            case .disconnected: return "No microphone is connected. Connect one, or choose another in Settings → Audio."
            case .selectionFailed: return "Could not select this microphone. Check Settings → Audio."
            case .lidClosed: return "MacBook mic is off with the lid closed. Open the lid or select an external mic."
            case .channelUnavailable: return "The microphone input of this interface is unavailable. Check the interface."
            case .converter: return "Could not convert the microphone audio format."
            }
        }
    }

    let device: AudioInputDevice
    /// The chosen microphone was not there, and this one records in its place.
    let isStandIn: Bool

    public static func usesSoloMic(_ name: String) -> Bool {
        let normalized = name.lowercased()
        return normalized.contains("scarlett solo") &&
            (normalized.contains("4th gen") || normalized.contains("4th generation"))
    }

    private static let builtInUID = "BuiltInMicrophoneDevice"

    /// A pinned microphone always wins while it is connected. Without one the system default is used, except that a
    /// Bluetooth default gives way to the Mac's own microphone, so headphones keep their listening quality.
    /// Bluetooth is used when the Mac's own microphone is not usable, then any microphone on a cable. Nothing is refused
    /// while a real microphone is connected.
    static func resolve(preferredUID: String?, defaultID: AudioDeviceID?, devices: [AudioInputDevice],
                        lidClosed: Bool, excluding failed: AudioDeviceID? = nil) throws -> AudioInputDevice {
        let usable = devices.filter { $0.id != failed && !(lidClosed && $0.uid == builtInUID) }
        if let preferredUID, let pinned = usable.first(where: { $0.uid == preferredUID })
            ?? usable.first(where: { isSameProduct($0.uid, preferredUID) }) { return pinned }
        let own = usable.first { $0.uid == builtInUID }
        let system = usable.first { $0.id == defaultID }
        if let system, !system.isBluetooth { return system }
        if let input = own ?? system ?? usable.first(where: \.isBluetooth) ?? usable.first(where: \.isWired) { return input }
        let isLidTheReason = lidClosed && devices.contains { $0.uid == builtInUID && ($0.id == defaultID || $0.uid == preferredUID) }
        throw isLidTheReason ? Failure.lidClosed : Failure.disconnected
    }

    /// macOS puts the USB port into the UID of a device that has no serial number, so another port gives another UID.
    /// "AppleUSBAudioEngine:maker:product:serial or port:interface"
    private static func isSameProduct(_ a: String, _ b: String) -> Bool {
        let a = a.split(separator: ":"), b = b.split(separator: ":")
        return a.count > 3 && b.count > 3 && a[0] == "AppleUSBAudioEngine" && a[0...2] == b[0...2]
    }

    /// The input a dictation would use now, nil when there is none.
    public static func nextInput(preferredUID: String?, from devices: [AudioInputDevice]) -> AudioInputDevice? {
        try? resolve(preferredUID: preferredUID, defaultID: defaultInputID(), devices: devices, lidClosed: isLidClosed())
    }

    /// False when `input` records only because the chosen microphone is not there.
    public static func isChosen(_ input: AudioInputDevice, preferredUID: String?) -> Bool {
        preferredUID.map { $0 == input.uid || isSameProduct($0, input.uid) } ?? true
    }

    /// True when a Bluetooth default is being passed over for the Mac's own microphone.
    public static func passesOverBluetooth(in devices: [AudioInputDevice]) -> Bool {
        let id = defaultInputID()
        return devices.first { $0.id == id }?.isBluetooth == true && nextInput(preferredUID: nil, from: devices)?.isBluetooth == false
    }

    private static func isLidClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let state = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString,
                                                    kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (state as? Bool) == true
    }

    private static func currentDevice(_ unit: AudioUnit) -> AudioDeviceID? {
        var value = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                   kAudioUnitScope_Global, 0, &value, &size) == noErr,
              value != kAudioObjectUnknown else { return nil }
        return value
    }

    public static func defaultInputID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &value) == noErr
        else { return nil }
        return value
    }

    static func select(preferredUID: String?, excluding failed: AudioDeviceID? = nil) throws -> Self {
        let devices = LiveAudioCapture.availableInputDevices()
        let input = try resolve(preferredUID: preferredUID, defaultID: defaultInputID(), devices: devices,
                                lidClosed: isLidClosed(), excluding: failed)
        return Self(device: input, isStandIn: !isChosen(input, preferredUID: preferredUID))
    }

    func bind(_ unit: AudioUnit) throws {
        var id = device.id
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                   0, &id, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr
        else { throw Failure.selectionFailed }
        try verify(unit)
    }

    func verify(_ unit: AudioUnit) throws {
        guard Self.currentDevice(unit) == device.id else { throw Failure.selectionFailed }
    }
}
