import Foundation
import Testing
@testable import JustDaberAudio

@Suite struct MicrophoneRouteTests {
    private let builtin = AudioInputDevice(id: 9, uid: "BuiltInMicrophoneDevice",
                                           name: "MacBook Pro Microphone", isBluetooth: false)
    private let solo = AudioInputDevice(id: 11, uid: "solo", name: "Scarlett Solo 4th Gen", isBluetooth: false)

    private let airpods = AudioInputDevice(id: 21, uid: "airpods", name: "AirPods Pro", isBluetooth: true)

    private func pick(pin: String? = nil, default id: UInt32?, _ devices: [AudioInputDevice],
                      lidClosed: Bool = false) throws -> AudioInputDevice {
        try MicrophoneRoute.resolve(preferredUID: pin, defaultID: id, devices: devices, lidClosed: lidClosed)
    }

    @Test func bluetoothDefaultUsesTheMacMicrophone() throws {
        #expect(try pick(default: airpods.id, [airpods, solo, builtin]) == builtin)
    }

    @Test func bluetoothStaysWhenTheMacMicrophoneIsNotUsable() throws {
        #expect(try pick(default: airpods.id, [airpods, builtin], lidClosed: true) == airpods)
        #expect(try pick(default: airpods.id, [airpods]) == airpods)
        #expect(try pick(default: airpods.id, [airpods, solo]) == airpods)
    }

    @Test func pinWinsWhileItIsConnected() throws {
        #expect(try pick(pin: airpods.uid, default: airpods.id, [airpods, builtin]) == airpods)
        #expect(try pick(pin: solo.uid, default: airpods.id, [airpods, builtin, solo]) == solo)
        #expect(try pick(pin: solo.uid, default: builtin.id, [builtin, solo], lidClosed: true) == solo)
    }

    @Test func anotherMicrophoneStandsInForAMissingPin() throws {
        let yeti = AudioInputDevice(id: 31, uid: "yeti", name: "Yeti", isBluetooth: false)
        #expect(try pick(pin: solo.uid, default: yeti.id, [builtin, yeti, airpods]) == yeti)
        #expect(try pick(pin: solo.uid, default: airpods.id, [airpods, builtin]) == builtin)
        #expect(try pick(pin: solo.uid, default: builtin.id, [airpods, builtin], lidClosed: true) == airpods)
        #expect(try pick(pin: builtin.uid, default: solo.id, [builtin, solo], lidClosed: true) == solo)
        #expect(throws: MicrophoneRoute.Failure.disconnected) { try pick(pin: solo.uid, default: nil, []) }
        #expect(throws: MicrophoneRoute.Failure.lidClosed) {
            try pick(pin: solo.uid, default: builtin.id, [builtin], lidClosed: true)
        }
    }

    /// macOS can keep the Mac's own microphone as the default, with the lid closed over it.
    @Test func aConnectedMicrophoneNobodyChoseIsBetterThanAnError() throws {
        let usb = AudioInputDevice(id: 51, uid: "usb", name: "USB Mic", isBluetooth: false, isWired: true)
        let loopback = AudioInputDevice(id: 52, uid: "loopback", name: "Loopback", isBluetooth: false)
        #expect(try pick(default: builtin.id, [builtin, loopback, usb], lidClosed: true) == usb)
        #expect(try pick(pin: solo.uid, default: nil, [loopback, usb]) == usb)
        #expect(try pick(default: builtin.id, [builtin, usb, airpods], lidClosed: true) == airpods)
        // A virtual input would record silence, so it is used only when it was chosen.
        #expect(throws: MicrophoneRoute.Failure.lidClosed) { try pick(default: builtin.id, [builtin, loopback], lidClosed: true) }
    }

    @Test func theSameMicrophoneInAnotherPortIsStillThePin() throws {
        func usb(_ id: UInt32, _ rest: String) -> AudioInputDevice {
            AudioInputDevice(id: id, uid: "AppleUSBAudioEngine:" + rest, name: rest, isBluetooth: false)
        }
        let moved = usb(41, "Maker:Mic One:14200000:1"), other = usb(42, "Maker:Mic Two:14100000:1")
        #expect(try pick(pin: "AppleUSBAudioEngine:Maker:Mic One:14100000:1", default: builtin.id, [builtin, other, moved]) == moved)
    }

    @Test func aFailedMicrophoneIsNotChosenAgain() throws {
        #expect(try MicrophoneRoute.resolve(preferredUID: solo.uid, defaultID: solo.id, devices: [solo, builtin],
                                            lidClosed: false, excluding: solo.id) == builtin)
        #expect(throws: MicrophoneRoute.Failure.disconnected) {
            try MicrophoneRoute.resolve(preferredUID: nil, defaultID: solo.id, devices: [solo], lidClosed: false, excluding: solo.id)
        }
    }

    @Test func otherDefaultsStay() throws {
        #expect(try pick(default: solo.id, [airpods, builtin, solo]) == solo)
        #expect(try pick(default: builtin.id, [airpods, builtin]) == builtin)
        #expect(try pick(default: builtin.id, [airpods, builtin], lidClosed: true) == airpods)
        #expect(throws: MicrophoneRoute.Failure.lidClosed) { try pick(default: builtin.id, [builtin], lidClosed: true) }
        #expect(try pick(default: nil, [airpods, builtin]) == builtin)
    }

    @Test func eachRecordingFollowsTheCurrentDevices() throws {
        #expect(try pick(default: solo.id, [builtin, solo]) == solo)
        #expect(try pick(default: airpods.id, [builtin, solo, airpods]) == builtin)
        #expect(try pick(default: airpods.id, [builtin, solo, airpods], lidClosed: true) == airpods)
        #expect(try pick(default: builtin.id, [builtin]) == builtin)
    }
}
