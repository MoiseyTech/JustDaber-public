import CoreAudio
import Foundation

/// Keeps a USB interface streaming for a while after a dictation, so the next one starts at once.
/// macOS waits the device's lock delay on every start (512 ms on the Scarlett Solo 4th Gen), however short the pause.
/// Only the output side is opened, with silence, so no microphone is in use between dictations.
final class InterfaceHold: @unchecked Sendable {
    typealias Release = () -> Void

    private let lock = NSLock()
    private let open: (AudioDeviceID) -> Release?
    private let schedule: (TimeInterval, @escaping @Sendable () -> Void) -> Void
    private var seconds: TimeInterval = 0
    /// Only the timer of the last dictation may end the hold.
    private var latest = 0
    private var held: (device: AudioDeviceID, release: Release)?

    init(open: @escaping (AudioDeviceID) -> Release? = InterfaceHold.openSilentOutput,
         schedule: @escaping (TimeInterval, @escaping @Sendable () -> Void) -> Void = { delay, work in
             DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
         }) {
        self.open = open
        self.schedule = schedule
    }

    var heldDevice: AudioDeviceID? { lock.withLock { held?.device } }

    /// Zero turns it off and lets go of a held device.
    func setDuration(_ value: TimeInterval) {
        lock.withLock { seconds = value }
        if value <= 0 { release() }
    }

    /// Call while the device is still running: joining a running device takes no time.
    func extend(_ device: AudioDeviceID) {
        lock.withLock {
            guard seconds > 0 else { return }
            if held?.device != device {
                held?.release()
                held = open(device).map { (device, $0) }
            }
            guard held != nil else { return }
            latest += 1
            let id = latest
            schedule(seconds) { [weak self] in self?.expire(id) }
        }
    }

    private func expire(_ id: Int) {
        lock.withLock {
            guard id == latest else { return }
            held?.release()
            held = nil
        }
    }

    func release() {
        lock.withLock {
            held?.release()
            held = nil
        }
    }

    deinit { held?.release() }

    // MARK: - Core Audio

    /// Nil for anything but a USB device that also has an output.
    static func openSilentOutput(_ device: AudioDeviceID) -> Release? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0
        var size: UInt32 = 4
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr,
              transport == kAudioDeviceTransportTypeUSB else { return nil }
        address.mSelector = kAudioDevicePropertyStreams
        address.mScope = kAudioObjectPropertyScopeOutput
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return nil }

        var created: AudioDeviceIOProcID?
        guard AudioDeviceCreateIOProcID(device, { _, _, _, _, output, _, _ in
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            return noErr
        }, nil, &created) == noErr, let proc = created else { return nil }
        // Without this the silent client would also count as using the microphone.
        guard disableInput(device, proc), AudioDeviceStart(device, proc) == noErr else {
            AudioDeviceDestroyIOProcID(device, proc)
            return nil
        }
        return {
            AudioDeviceStop(device, proc)
            AudioDeviceDestroyIOProcID(device, proc)
        }
    }

    private static func disableInput(_ device: AudioDeviceID, _ proc: AudioDeviceIOProcID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyIOProcStreamUsage,
            mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              let flags = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn),
              Int(size) > flags else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
        defer { raw.deallocate() }
        memset(raw, 0, Int(size))
        let usage = raw.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        usage.pointee.mIOProc = unsafeBitCast(proc, to: UnsafeMutableRawPointer.self)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return false }
        memset(raw + flags, 0, Int(size) - flags)
        return AudioObjectSetPropertyData(device, &address, 0, nil, size, raw) == noErr
    }
}
