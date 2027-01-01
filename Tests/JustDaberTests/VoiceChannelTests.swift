import AVFoundation
import Foundation
import Testing
@testable import JustDaberAudio

/// Which channel of an interface is heard. Before 1.2.0 only channel 1 of a stereo device was,
/// and a device with three channels or more was silent, except the Scarlett Solo 4th Gen.
@Suite struct VoiceChannelTests {
    /// 10 ms buffers at 48 kHz. `level(channel, buffer)` is the peak of a sine on that channel.
    private func play(_ voice: inout VoiceChannel, channels: Int, buffers: Int, level: (Int, Int) -> Float) throws -> [Float] {
        let format = channels <= 2
            ? try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: AVAudioChannelCount(channels)))
            : AVAudioFormat(standardFormatWithSampleRate: 48000, channelLayout:
                try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))))
        var heard: [Float] = []
        for b in 0..<buffers {
            let source = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
            source.frameLength = 480
            for c in 0..<channels {
                for i in 0..<480 { source.floatChannelData![c][i] = level(c, b) * sinf(0.05 * Float(b * 480 + i)) }
            }
            let mono = voice.mono(from: source)
            #expect(mono.format.channelCount == 1 && mono.frameLength == 480)
            heard.append(UnsafeBufferPointer(start: mono.floatChannelData![0], count: 480).map(abs).max() ?? 0)
        }
        return heard
    }

    @Test(arguments: [(1, 0), (2, 0), (2, 1), (4, 0), (4, 1), (4, 3), (8, 5), (18, 11)])
    func theVoiceIsHeardOnAnyInput(channels: Int, live: Int) throws {
        var voice = try VoiceChannel(deviceName: "Interface", channelNames: Array(repeating: "", count: channels))
        let heard = try play(&voice, channels: channels, buffers: 20) { c, b in c == live ? (b < 5 ? 0.0002 : 0.2) : 0.0002 }
        #expect(heard[5] > 0.15, "the first syllable must not be lost")
        #expect(heard[6...].allSatisfy { $0 > 0.19 })
    }

    @Test func aStereoMicrophoneStaysOnItsFirstChannel() throws {
        var voice = try VoiceChannel(deviceName: "Dock", channelNames: ["Front Left", "Front Right"])
        let heard = try play(&voice, channels: 2, buffers: 30) { c, _ in c == 0 ? 0.20 : 0.25 }
        #expect(heard.allSatisfy { $0 < 0.21 })
    }

    @Test func aPauseBetweenWordsDoesNotMoveIt() throws {
        var voice = try VoiceChannel(deviceName: "Interface", channelNames: ["Input 1", "Input 2"])
        // Speech on input 2, half a second of quiet with some hiss on input 1, speech again.
        let heard = try play(&voice, channels: 2, buffers: 80) { c, b in c == 1 ? (b < 15 || b >= 65 ? 0.1 : 0.0005) : 0.001 }
        #expect(heard[20..<60].allSatisfy { $0 < 0.0008 })
        #expect(heard[65] > 0.09)
    }

    @Test func soundPlayedByTheMacIsNeverHeard() throws {
        var voice = try VoiceChannel(deviceName: "Scarlett 2i2 4th Gen", channelNames: ["Input 1", "Input 2", "Loopback 1", "Loopback 2"])
        #expect(try play(&voice, channels: 4, buffers: 10) { c, _ in c >= 2 ? 0.5 : 0 }.allSatisfy { $0 == 0 })
    }

    @Test func theScarlettSoloUsesItsXLRInputOnly() throws {
        for active in 0..<4 {
            var voice = try VoiceChannel(deviceName: "Scarlett Solo 4th Gen", channelNames: Array(repeating: "", count: 4))
            let heard = try play(&voice, channels: 4, buffers: 5) { c, _ in c == active ? 0.25 : 0 }
            #expect(heard.allSatisfy { active == 1 ? $0 > 0.2 : $0 == 0 })
        }
        #expect(!MicrophoneRoute.usesSoloMic("Scarlett Solo 3rd Gen"))
        #expect(!MicrophoneRoute.usesSoloMic("Scarlett 2i2 4th Gen"))
        #expect(throws: MicrophoneRoute.Failure.channelUnavailable) {
            _ = try VoiceChannel(deviceName: "Scarlett Solo 4th Gen", channelNames: [""])
        }
    }
}
