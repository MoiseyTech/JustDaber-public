import Foundation
import Testing
@testable import JustDaberAudio
@testable import JustDaberCore

@Suite struct InterfaceHoldTests {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.withLock { items.append(s) } }
        var all: [String] { lock.withLock { items } }
    }

    private func make(_ log: Log, opens: Bool = true) -> InterfaceHold {
        InterfaceHold { id in
            log.add("open \(id)")
            return opens ? { log.add("close \(id)") } : nil
        }
    }

    @Test func offByDefaultAndWhenSwitchedOff() {
        let log = Log(), hold = make(log)
        hold.extend(1)
        #expect(log.all.isEmpty)
        hold.setDuration(60)
        hold.extend(1)
        #expect(hold.heldDevice == 1)
        hold.setDuration(0)
        #expect(hold.heldDevice == nil)
        #expect(log.all == ["open 1", "close 1"])
    }

    @Test func oneHoldPerDeviceAndNoneLeftBehind() {
        let log = Log(), hold = make(log)
        hold.setDuration(60)
        hold.extend(1)
        hold.extend(1)
        hold.extend(2)
        hold.release()
        hold.release()
        #expect(log.all == ["open 1", "close 1", "open 2", "close 2"])
    }

    @Test func fiveMinutesCountFromTheLastDictation() {
        let log = Log()
        var timers: [@Sendable () -> Void] = []
        let hold = InterfaceHold(open: { id in log.add("open \(id)"); return { log.add("close \(id)") } },
                                 schedule: { seconds, work in #expect(seconds == 300); timers.append(work) })
        hold.setDuration(300)
        hold.extend(1)
        hold.extend(1)
        timers[0]()
        #expect(hold.heldDevice == 1, "the timer of the earlier dictation must not end the later hold")
        timers[1]()
        #expect(log.all == ["open 1", "close 1"])
    }

    @Test func aDeviceThatCannotBeHeldIsLeftAlone() {
        let log = Log(), hold = make(log, opens: false)
        hold.setDuration(60)
        hold.extend(1)
        #expect(hold.heldDevice == nil)
        #expect(InterfaceHold.openSilentOutput(0) == nil)
    }

    @Test func settingIsOnUnlessTurnedOff() throws {
        #expect(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).keepInterfaceReady)
        var off = AppSettings()
        off.keepInterfaceReady = false
        #expect(try !JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(off)).keepInterfaceReady)
    }
}
