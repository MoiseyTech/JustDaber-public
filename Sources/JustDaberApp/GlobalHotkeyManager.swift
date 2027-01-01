import Foundation
import Carbon
import AppKit
import JustDaberCore

/// Carbon + `NSEvent.flagsChanged` global hotkey manager.
/// - Regular combinations (`Option + Space`, `F5`, `Esc`) use Carbon `RegisterEventHotKey` (zero Input Monitoring permission!).
/// - Single standalone modifier keys (such as **Right Option** `keyCode == 61`) use `NSEvent` `.flagsChanged` monitors so users can bind a single modifier key cleanly!
/// - Dynamically binds `cancelBinding` (default `Esc`) ONLY while a dictation session is active (`starting`/`recording`/`finalizing`).
@MainActor
public final class GlobalHotkeyManager {
    private enum HotkeyID: UInt32 {
        case primary = 1
        case mixedOneShot = 2
        case recovery = 3
        case activeCancel = 4
        case activeMute = 5
        case polish = 6
    }

    private var mouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var requireDoubleTap = false
    private var firstTap: Double?
    public var onMouseToggle: (() -> Void)?
    public var onPrimaryKeyDown: (() -> Void)?
    public var onPrimaryKeyUp: (() -> Void)?
    public var onMixedKeyDown: (() -> Void)?
    public var onMixedKeyUp: (() -> Void)?
    public var onRecoveryPressed: (() -> Void)?
    public var onPolishPressed: (() -> Void)?
    public var onEscapePressed: (() -> Void)?
    public var onMutePressed: (() -> Void)?

    private var eventHandlerRef: EventHandlerRef?
    private var primaryRef: EventHotKeyRef?
    private var mixedRef: EventHotKeyRef?
    private var recoveryRef: EventHotKeyRef?
    private var polishRef: EventHotKeyRef?
    private var cancelRef: EventHotKeyRef?
    private var muteRef: EventHotKeyRef?

    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?

    private var currentPrimary: HotkeyBinding = .defaultPrimary
    private var currentMixed: HotkeyBinding = .defaultMixedOneShot
    private var currentRecovery: HotkeyBinding = .defaultRecovery
    private var currentPolish: HotkeyBinding = .defaultPolish
    private var currentCancel: HotkeyBinding = .defaultCancel
    private var currentMute: HotkeyBinding = .defaultMute
    private var isCancelCaptureActive: Bool = false
    private var polishEnabled = true
    private var muteEnabled = true
    /// True while Settings records a new shortcut: nothing fires, and the keys reach the Settings window.
    private(set) var isPaused = false

    private var isPrimaryPhysicallyDown = false
    private var isMixedPhysicallyDown = false
    private var activeSingleModifiersDown: Set<UInt32> = []
    private var lastTriggerTimestampMs: Double = 0
    private let clock = SystemMonotonicClock()

    private static let signatureFourCC: OSType = 0x4A444252 // 'JDBR'

    public init() {
        installCarbonEventHandler()
    }

    func configureExtras(doubleTap: Bool, mouse: Int) {
        requireDoubleTap = doubleTap
        firstTap = nil
        if let monitor = mouseMonitor { NSEvent.removeMonitor(monitor); mouseMonitor = nil }
        if let monitor = localMouseMonitor { NSEvent.removeMonitor(monitor); localMouseMonitor = nil }
        guard (2...4).contains(mouse) else { return }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .otherMouseDown) { [weak self] e in
            if e.buttonNumber == mouse { Task { @MainActor in if self?.isPaused == false { self?.onMouseToggle?() } } }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { [weak self] e in
            if e.buttonNumber == mouse, self?.isPaused == false { self?.onMouseToggle?() }
            return e
        }
    }

    deinit {
        if let monitor = mouseMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = localMouseMonitor { NSEvent.removeMonitor(monitor) }
        if let r = primaryRef { UnregisterEventHotKey(r) }
        if let r = mixedRef { UnregisterEventHotKey(r) }
        if let r = recoveryRef { UnregisterEventHotKey(r) }
        if let r = polishRef { UnregisterEventHotKey(r) }
        if let r = cancelRef { UnregisterEventHotKey(r) }
        if let r = muteRef { UnregisterEventHotKey(r) }
        if let h = eventHandlerRef { RemoveEventHandler(h) }
        if let g = globalFlagsMonitor { NSEvent.removeMonitor(g) }
        if let l = localFlagsMonitor { NSEvent.removeMonitor(l) }
    }

    public func applyBindings(
        primary: HotkeyBinding,
        mixedOneShot: HotkeyBinding,
        recovery: HotkeyBinding,
        polish: HotkeyBinding = .defaultPolish,
        polishEnabled: Bool = true,
        cancel: HotkeyBinding = .defaultCancel,
        mute: HotkeyBinding = .defaultMute,
        muteEnabled: Bool = true
    ) {
        currentPrimary = primary
        currentMixed = mixedOneShot
        currentRecovery = recovery
        currentPolish = polish
        currentCancel = cancel
        currentMute = mute
        self.polishEnabled = polishEnabled
        self.muteEnabled = muteEnabled
        registerCurrentBindings()
    }

    public func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        registerCurrentBindings()
    }

    private func registerCurrentBindings() {
        unregisterMainHotkeys()
        if let previous = globalFlagsMonitor { NSEvent.removeMonitor(previous); globalFlagsMonitor = nil }
        activeSingleModifiersDown.removeAll()
        guard !isPaused else { updateFlagsMonitorsIfNeeded(); return }
        let primary = currentPrimary, mixedOneShot = currentMixed, recovery = currentRecovery, polish = currentPolish

        if !primary.isSingleModifier {
            primaryRef = register(binding: primary, id: .primary)
        }
        if !mixedOneShot.isSingleModifier && mixedOneShot != primary {
            mixedRef = register(binding: mixedOneShot, id: .mixedOneShot)
        }
        if !recovery.isSingleModifier && recovery != primary && recovery != mixedOneShot {
            recoveryRef = register(binding: recovery, id: .recovery)
        }
        if polishEnabled && !polish.isSingleModifier && polish != primary && polish != mixedOneShot && polish != recovery {
            polishRef = register(binding: polish, id: .polish)
        }

        if isCancelCaptureActive {
            setEscapeCaptureActive(false)
            setEscapeCaptureActive(true)
        }
        updateFlagsMonitorsIfNeeded()
    }

    /// Binds or unbinds the active cancellation & temporary mute shortcuts ONLY while dictating/processing.
    public func setEscapeCaptureActive(_ active: Bool) {
        isCancelCaptureActive = active
        if active && !isPaused {
            if !currentCancel.isSingleModifier && cancelRef == nil {
                cancelRef = register(binding: currentCancel, id: .activeCancel)
            }
            if muteEnabled && !currentMute.isSingleModifier && muteRef == nil && currentMute != currentCancel {
                muteRef = register(binding: currentMute, id: .activeMute)
            }
        } else {
            if let r = cancelRef {
                UnregisterEventHotKey(r)
                cancelRef = nil
            }
            if let m = muteRef {
                UnregisterEventHotKey(m)
                muteRef = nil
            }
        }
        updateFlagsMonitorsIfNeeded()
    }

    /// Resets physical key states after sleep/wake so a lost `keyUp` never leaves Hold-to-Talk stuck (B04).
    public func resetKeyStatesAfterWake() {
        isPrimaryPhysicallyDown = false
        isMixedPhysicallyDown = false
        activeSingleModifiersDown.removeAll()
    }

    // MARK: - Single-Modifier (`flagsChanged`) Support (e.g. Right Option)

    private func updateFlagsMonitorsIfNeeded() {
        let needsMonitor = !isPaused && (currentPrimary.isSingleModifier
            || currentMixed.isSingleModifier
            || currentRecovery.isSingleModifier
            || (polishEnabled && currentPolish.isSingleModifier)
            || (isCancelCaptureActive && (currentCancel.isSingleModifier || (muteEnabled && currentMute.isSingleModifier))))

        if needsMonitor {
            if globalFlagsMonitor == nil {
                globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                    Task { @MainActor in
                        self?.handleFlagsChanged(event)
                    }
                }
            }
            if localFlagsMonitor == nil {
                localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                    self?.handleFlagsChanged(event)
                    return event
                }
            }
        } else {
            if let g = globalFlagsMonitor { NSEvent.removeMonitor(g); globalFlagsMonitor = nil }
            if let l = localFlagsMonitor { NSEvent.removeMonitor(l); localFlagsMonitor = nil }
            activeSingleModifiersDown.removeAll()
        }
    }

    /// Entry point of both modifier-key monitors.
    func handleFlagsChanged(_ event: NSEvent) {
        let code = UInt32(event.keyCode)
        guard HotkeyBinding.isStandaloneModifierKeyCode(code) else { return }

        let relevantFlags = event.modifierFlags.intersection([.option, .control, .command, .shift, .function])
        let expectedFlag = Self.modifierFlag(forKeyCode: code)
        let isNowDown = relevantFlags.contains(expectedFlag) && Self.isThisSideDown(code, event.modifierFlags)
        let wasDown = activeSingleModifiersDown.contains(code)

        if isNowDown && !wasDown {
            // Only trigger if no OTHER modifier key is simultaneously held (so Cmd+Option shortcuts aren't hijacked)
            guard relevantFlags == expectedFlag else { return }
            activeSingleModifiersDown.insert(code)
            dispatchSingleModifierTransition(keyCode: code, isDown: true)
        } else if !isNowDown && wasDown {
            activeSingleModifiersDown.remove(code)
            dispatchSingleModifierTransition(keyCode: code, isDown: false)
        }
    }

    private func dispatchSingleModifierTransition(keyCode: UInt32, isDown: Bool) {
        let now = clock.nowMilliseconds()

        if isCancelCaptureActive && currentCancel.isSingleModifier && currentCancel.keyCode == keyCode {
            if isDown { onEscapePressed?() }
            return
        }
        if isCancelCaptureActive && muteEnabled && currentMute.isSingleModifier && currentMute.keyCode == keyCode {
            if isDown { onMutePressed?() }
            return
        }
        if currentPrimary.isSingleModifier && currentPrimary.keyCode == keyCode {
            if requireDoubleTap {
                guard isDown else { return }
                if let first = firstTap, (65...380).contains(now - first) {
                    firstTap = nil
                    onPrimaryKeyDown?()
                } else { firstTap = now }
                return
            }
            if isDown {
                guard (now - lastTriggerTimestampMs) > 65 else { return }
                lastTriggerTimestampMs = now
                onPrimaryKeyDown?()
            } else {
                onPrimaryKeyUp?()
            }
            return
        }
        if currentMixed.isSingleModifier && currentMixed.keyCode == keyCode {
            if isDown {
                guard (now - lastTriggerTimestampMs) > 65 else { return }
                lastTriggerTimestampMs = now
                onMixedKeyDown?()
            } else {
                onMixedKeyUp?()
            }
            return
        }
        if currentRecovery.isSingleModifier && currentRecovery.keyCode == keyCode {
            if isDown { onRecoveryPressed?() }
            return
        }
        if polishEnabled && currentPolish.isSingleModifier && currentPolish.keyCode == keyCode {
            if isDown { onPolishPressed?() }
        }
    }

    /// `.command` stays set while the other ⌘ is held, which hid the release of this one and swallowed its next press.
    /// The low bits (IOLLEvent.h, NX_DEVICE…KEYMASK) tell left from right. Without any of them, trust the shared flag.
    private static func isThisSideDown(_ code: UInt32, _ flags: NSEvent.ModifierFlags) -> Bool {
        let sides: [UInt32: (own: UInt, other: UInt)] = [
            59: (0x0001, 0x2000), 62: (0x2000, 0x0001), 56: (0x0002, 0x0004), 60: (0x0004, 0x0002),
            55: (0x0008, 0x0010), 54: (0x0010, 0x0008), 58: (0x0020, 0x0040), 61: (0x0040, 0x0020)
        ]
        guard let side = sides[code], flags.rawValue & (side.own | side.other) != 0 else { return true }
        return flags.rawValue & side.own != 0
    }

    private static func modifierFlag(forKeyCode code: UInt32) -> NSEvent.ModifierFlags {
        switch code {
        case 58, 61: return .option
        case 59, 62: return .control
        case 54, 55: return .command
        case 56, 60: return .shift
        case 63:     return .function
        default:     return []
        }
    }

    // MARK: - Carbon Registration

    private func unregisterMainHotkeys() {
        if let r = primaryRef { UnregisterEventHotKey(r); primaryRef = nil }
        if let r = mixedRef { UnregisterEventHotKey(r); mixedRef = nil }
        if let r = recoveryRef { UnregisterEventHotKey(r); recoveryRef = nil }
        if let r = polishRef { UnregisterEventHotKey(r); polishRef = nil }
        if let r = cancelRef { UnregisterEventHotKey(r); cancelRef = nil }
        if let m = muteRef { UnregisterEventHotKey(m); muteRef = nil }
        resetKeyStatesAfterWake()
    }

    private func register(binding: HotkeyBinding, id: HotkeyID) -> EventHotKeyRef? {
        let hotKeyID = EventHotKeyID(signature: Self.signatureFourCC, id: id.rawValue)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            binding.keyCode,
            binding.carbonModifiers,
            hotKeyID,
            GetEventDispatcherTarget(),
            0,
            &ref
        )
        return status == noErr ? ref : nil
    }

    private func installCarbonEventHandler() {
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, eventRef, userData in
            guard let eventRef, let userData else { return OSStatus(eventNotHandledErr) }
            let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            var hkID = EventHotKeyID()
            let err = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            guard err == noErr, hkID.signature == GlobalHotkeyManager.signatureFourCC else {
                return OSStatus(eventNotHandledErr)
            }
            let kind = GetEventKind(eventRef)
            MainActor.assumeIsolated {
                manager.handleCarbonHotKeyEvent(rawID: hkID.id, eventKind: kind)
            }
            return noErr
        }

        InstallEventHandler(
            GetEventDispatcherTarget(),
            callback,
            eventTypes.count,
            &eventTypes,
            selfPtr,
            &eventHandlerRef
        )
    }

    private func handleCarbonHotKeyEvent(rawID: UInt32, eventKind: UInt32) {
        guard let id = HotkeyID(rawValue: rawID) else { return }
        let isPressed = (eventKind == UInt32(kEventHotKeyPressed))
        let now = clock.nowMilliseconds()

        switch id {
        case .primary:
            if isPressed {
                guard !isPrimaryPhysicallyDown, (now - lastTriggerTimestampMs) > 65 else { return }
                isPrimaryPhysicallyDown = true
                lastTriggerTimestampMs = now
                onPrimaryKeyDown?()
            } else {
                isPrimaryPhysicallyDown = false
                onPrimaryKeyUp?()
            }

        case .mixedOneShot:
            if isPressed {
                guard !isMixedPhysicallyDown, (now - lastTriggerTimestampMs) > 65 else { return }
                isMixedPhysicallyDown = true
                lastTriggerTimestampMs = now
                onMixedKeyDown?()
            } else {
                isMixedPhysicallyDown = false
                onMixedKeyUp?()
            }

        case .recovery:
            if isPressed {
                onRecoveryPressed?()
            }

        case .polish:
            if isPressed {
                onPolishPressed?()
            }

        case .activeCancel:
            if isPressed {
                onEscapePressed?()
            }

        case .activeMute:
            if isPressed {
                onMutePressed?()
            }
        }
    }
}
