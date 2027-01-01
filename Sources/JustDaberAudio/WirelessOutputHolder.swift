import CoreAudio
import Foundation

/// Keeps an output listening while its volume is lowered.
public protocol OutputHolding: Sendable {
    func hold(device: AudioDeviceID)
    func release()
}

/// Sends silence to a Bluetooth output from the moment its volume goes down until it is back up.
/// About two seconds after the last sound macOS stops sending to AirPods, and a volume set after that is shown on the Mac
/// but not taken by the AirPods, which stay at the lowered level. Wired outputs do not need this and are left alone.
/// Starting an output can take a while, so everything runs on a queue of its own.
public final class WirelessOutputHolder: OutputHolding, @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.justdaber.JustDaber.outputHold", qos: .userInitiated)
    private let tail: TimeInterval
    private let applies: @Sendable (AudioDeviceID) -> Bool
    // Only used on `queue`.
    private var running: (device: AudioDeviceID, proc: AudioDeviceIOProcID)?
    private var round = 0

    /// `tail` is how long the silence goes on after `release`, so that the restored volume still arrives.
    public init(tail: TimeInterval = 1, applies: @escaping @Sendable (AudioDeviceID) -> Bool = WirelessOutputHolder.isBluetooth) {
        self.tail = tail
        self.applies = applies
    }

    public func hold(device: AudioDeviceID) {
        queue.async { [self] in
            round += 1
            guard running?.device != device else { return }
            stop()
            guard applies(device) else { return }
            var proc: AudioDeviceIOProcID?
            guard AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil, { _, _, _, output, _ in
                for buffer in UnsafeMutableAudioBufferListPointer(output) {
                    if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                }
            }) == noErr, let proc else { return }
            guard AudioDeviceStart(device, proc) == noErr else {
                AudioDeviceDestroyIOProcID(device, proc)
                return
            }
            running = (device, proc)
        }
    }

    public func release() {
        queue.async { [self] in
            let ended = round
            queue.asyncAfter(deadline: .now() + tail) { [self] in
                // A new dictation started meanwhile and still needs it.
                if round == ended { stop() }
            }
        }
    }

    private func stop() {
        guard let (device, proc) = running else { return }
        AudioDeviceStop(device, proc)
        AudioDeviceDestroyIOProcID(device, proc)
        running = nil
    }

    var isHolding: Bool { queue.sync { running != nil } }

    public static func isBluetooth(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }
}
