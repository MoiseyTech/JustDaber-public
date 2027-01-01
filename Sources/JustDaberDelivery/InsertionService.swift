import Foundation
import AppKit
import ApplicationServices
import Carbon
import Security
import JustDaberCore

/// Tracks the most recent external (non-JustDaber) application so even clicking "Start Dictation"
/// from the menu bar popover knows which app the user was typing in.
@MainActor
public final class ExternalAppFocusTracker {
    public static let shared = ExternalAppFocusTracker()

    public private(set) var lastExternalApp: NSRunningApplication?
    private var observer: NSObjectProtocol?

    private init() {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastExternalApp = front
        }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            if app.bundleIdentifier != Bundle.main.bundleIdentifier {
                Task { @MainActor in
                    self?.lastExternalApp = app
                }
            }
        }
    }

    public func currentOrLastExternalApp() -> NSRunningApplication? {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastExternalApp = front
            return front
        }
        return lastExternalApp
    }
}

/// Pure, testable TargetGuard decision logic (§10, B06, B07):
/// - Always blocks password fields (`AXSecureTextField` or `IsSecureEventInputEnabled`).
/// - Always blocks if user switched to a DIFFERENT application (different PID).
/// - Also blocks when macOS provides positive window/document/tab/field identity at BOTH start and delivery
///   and they differ (catching same-PID chat/tab/window switches in WhatsApp, Chrome, Notes, etc.),
///   WITHOUT over-blocking browsers/Electron when AX metadata is partial or unavailable (`nil`).
public enum TargetGuardDecision: Equatable, Sendable {
    case allow
    case block(DeliveryBlockReason)
}

public enum TargetGuardPolicy {
    public static func evaluate(
        originalPID: pid_t?,
        currentPID: pid_t?,
        wasSecureAtStart: Bool,
        isSecureInputEnabledNow: Bool,
        isCurrentAXElementSecure: Bool
    ) -> TargetGuardDecision {
        evaluate(
            originalPID: originalPID,
            currentPID: currentPID,
            originalWindowSignature: nil,
            currentWindowSignature: nil,
            originalElementSignature: nil,
            currentElementSignature: nil,
            wasSecureAtStart: wasSecureAtStart,
            isSecureInputEnabledNow: isSecureInputEnabledNow,
            isCurrentAXElementSecure: isCurrentAXElementSecure
        )
    }

    public static func evaluate(
        originalPID: pid_t?,
        currentPID: pid_t?,
        originalWindowSignature: String?,
        currentWindowSignature: String?,
        originalElementSignature: String?,
        currentElementSignature: String?,
        wasSecureAtStart: Bool,
        isSecureInputEnabledNow: Bool,
        isCurrentAXElementSecure: Bool
    ) -> TargetGuardDecision {
        if wasSecureAtStart || isSecureInputEnabledNow || isCurrentAXElementSecure {
            return .block(.securePasswordField)
        }
        guard let originalPID, let currentPID else {
            return .block(.noActiveTargetApp)
        }
        if currentPID != originalPID {
            return .block(.focusChangedDuringDictation)
        }
        if let origWin = normalizeWindowSignature(originalWindowSignature),
           let currWin = normalizeWindowSignature(currentWindowSignature),
           origWin != currWin {
            return .block(.focusChangedDuringDictation)
        }
        if let origElem = originalElementSignature, !origElem.isEmpty,
           let currElem = currentElementSignature, !currElem.isEmpty,
           origElem != currElem {
            return .block(.focusChangedDuringDictation)
        }
        return .allow
    }

    /// Strips volatile leading unread-badge prefixes like "(3) WhatsApp" so background notifications
    /// don't falsely look like switching chats or tabs.
    public static func normalizeWindowSignature(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let cleaned = trimmed.replacingOccurrences(of: #"^\(\d+\+?\)\s*"#, with: "", options: .regularExpression)
        return cleaned.isEmpty ? nil : cleaned
    }
}

/// Pure, testable decision rule preventing double-paste after direct Accessibility insertion (§10, §15.2).
public enum DirectInsertionDecision: Equatable, Sendable {
    case returnVerified
    case returnUnverifiedDoNotFallback
    case fallbackToClipboard

    public static func resolve(setStatusSuccess: Bool, verified: Bool) -> DirectInsertionDecision {
        guard setStatusSuccess else {
            return .fallbackToClipboard
        }
        return verified ? .returnVerified : .returnUnverifiedDoNotFallback
    }
}

/// Pure, testable clipboard ownership check preventing accidental paste or clobbering of newly copied user content (B09).
public enum ClipboardGuardPolicy {
    public static func shouldProceedWithPaste(
        currentChangeCount: Int,
        expectedChangeCount: Int,
        isSessionStillValid: Bool = true
    ) -> Bool {
        isSessionStillValid && (currentChangeCount == expectedChangeCount)
    }

    public static func shouldRestoreClipboard(currentChangeCount: Int, expectedChangeCount: Int) -> Bool {
        currentChangeCount == expectedChangeCount
    }
}

/// Pure, testable preflight policy separating Accessibility (`AXIsProcessTrusted`) from Post-Event (`CGPreflightPostEventAccess`).
public enum PermissionPreflightPolicy {
    public static func evaluate(
        axTrusted: Bool,
        postEventTrusted: Bool,
        requiresPostEvent: Bool
    ) -> DeliveryBlockReason? {
        if !axTrusted {
            return .accessibilityPermissionMissing
        }
        if requiresPostEvent && !postEventTrusted {
            return .postEventPermissionMissing
        }
        return nil
    }
}

/// Prevents nagging the user with repeated macOS permission prompts on every dictation once a missing permission is already known.
public struct PermissionPromptThrottle: Sendable, Equatable {
    private var promptedMissingAX = false
    private var promptedMissingPostEvent = false

    public init() {}

    /// Returns `true` ONLY the first time a missing permission is noticed (resets automatically if permission is granted and later lost).
    public mutating func shouldPromptForMissingAccessibility(isCurrentlyTrusted: Bool) -> Bool {
        if isCurrentlyTrusted {
            promptedMissingAX = false
            return false
        }
        if promptedMissingAX {
            return false
        }
        promptedMissingAX = true
        return true
    }

    public mutating func shouldPromptForMissingPostEvent(isCurrentlyTrusted: Bool) -> Bool {
        if isCurrentlyTrusted {
            promptedMissingPostEvent = false
            return false
        }
        if promptedMissingPostEvent {
            return false
        }
        promptedMissingPostEvent = true
        return true
    }

}

/// Live diagnostics collected strictly inside the running JustDaber app process itself.
public struct PermissionDiagnosticsSnapshot: Sendable, Equatable {
    public let axTrusted: Bool
    public let postEventTrusted: Bool
    public let processID: Int32
    public let appPath: String
    public let bundleID: String
    public let appVersion: String
    public let signatureStatus: String
    public let teamIdentifier: String
    public let cdHashShort: String
    public let designatedRequirement: String
    public let isAdHocSigned: Bool
    public let isTCCStableSignature: Bool

    public init(
        axTrusted: Bool,
        postEventTrusted: Bool,
        processID: Int32,
        appPath: String,
        bundleID: String,
        appVersion: String,
        signatureStatus: String,
        teamIdentifier: String,
        cdHashShort: String,
        designatedRequirement: String,
        isAdHocSigned: Bool,
        isTCCStableSignature: Bool
    ) {
        self.axTrusted = axTrusted
        self.postEventTrusted = postEventTrusted
        self.processID = processID
        self.appPath = appPath
        self.bundleID = bundleID
        self.appVersion = appVersion
        self.signatureStatus = signatureStatus
        self.teamIdentifier = teamIdentifier
        self.cdHashShort = cdHashShort
        self.designatedRequirement = designatedRequirement
        self.isAdHocSigned = isAdHocSigned
        self.isTCCStableSignature = isTCCStableSignature
    }
}

/// Pure, testable pre-write gate evaluated immediately before AX direct write or HID Cmd+V (§10, §15.2, B05–B09).
public enum PreWriteValidationPolicy {
    public static func evaluateBeforeWrite(
        isSessionCancelled: Bool,
        hasActiveSnapshot: Bool,
        targetDecision: TargetGuardDecision,
        clipboardChangeCountMatches: Bool = true
    ) -> TargetGuardDecision {
        if isSessionCancelled || !hasActiveSnapshot {
            return .block(.sessionCancelled)
        }
        if case .block(let reason) = targetDecision {
            return .block(reason)
        }
        if !clipboardChangeCountMatches {
            return .block(.focusChangedDuringDictation)
        }
        return .allow
    }
}

/// Captures target application/window/element at dictation start, enforces password-field & target-switch protection
/// right before writing (including after modifier-release waits), and performs single-attempt delivery via Accessibility
/// or host-only safe Clipboard + clean HID `Cmd+V` (layout-independent `kVK_ANSI_V`) with guarded async restore (§10, §15.2, B06–B09).
public actor MacTextInsertionService: TextDeliveryProvider {
    public static let transientPasteboardType = NSPasteboard.PasteboardType("local.justdaber.JustDaber.transient")
    /// Total time to keep transient dictation text on pasteboard after posting Cmd+V before restoring prior clipboard (ms).
    /// 380ms guarantees Chrome / Safari / WhatsApp / Electron finish reading NSPasteboard before restoration!
    public static let clipboardRestoreTotalDelayMs: Int = 380

    private struct TargetSnapshot {
        let sessionID: SessionID
        let pid: pid_t?
        let bundleID: String?
        let windowSignature: String?
        let elementSignature: String?
        let wasSecureAtStart: Bool
    }

    private struct SavedClipboardItem {
        let typesAndData: [(NSPasteboard.PasteboardType, Data)]
    }

    private let clock: MonotonicClockProtocol
    private var snapshots: [SessionID: TargetSnapshot] = [:]
    private var cancelledSessions: Set<SessionID> = []
    private var cancelledOrder: [SessionID] = []
    private var promptThrottle = PermissionPromptThrottle()
    private var pendingClipboardRestoreTask: Task<Void, Never>?
    private var pendingSavedClipboard: [SavedClipboardItem]?
    private var pendingExpectedChangeCount: Int?

    public init(clock: MonotonicClockProtocol = SystemMonotonicClock()) {
        self.clock = clock
        Task { @MainActor in
            _ = ExternalAppFocusTracker.shared
        }
    }

    // MARK: - Accessibility & Event Posting Permission Helpers

    public static func isAccessibilityTrusted(promptIfNeeded: Bool = false) -> Bool {
        if promptIfNeeded {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let opts = [key: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(opts)
        }
        return AXIsProcessTrusted()
    }

    public static func isAutoPasteFullyTrusted(promptIfNeeded: Bool = false) -> Bool {
        let ax = isAccessibilityTrusted(promptIfNeeded: promptIfNeeded)
        let post = CGPreflightPostEventAccess()
        return ax && post
    }

    /// Reads live permissions, bundle identity, and code-signing state directly from the current running JustDaber process.
    public static func collectInProcessDiagnostics() -> PermissionDiagnosticsSnapshot {
        let ax = AXIsProcessTrusted()
        let post = CGPreflightPostEventAccess()
        let pid = ProcessInfo.processInfo.processIdentifier
        let bundle = Bundle.main
        let appPath = bundle.bundlePath
        let bundleID = bundle.bundleIdentifier ?? "(unbundled)"
        let shortVer = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
        let buildVer = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "?"
        let appVersion = "\(shortVer) (\(buildVer))"

        var signatureStatus = "Unsigned / Unknown"
        var teamIdentifier = "not set"
        var cdHashShort = "unavailable"
        var designatedReq = "unavailable"
        var isAdHoc = true

        var secCode: SecCode?
        if SecCodeCopySelf([], &secCode) == errSecSuccess, let code = secCode {
            var staticCode: SecStaticCode?
            if SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let sCode = staticCode {
                var infoRef: CFDictionary?
                let flags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation)
                if SecCodeCopySigningInformation(sCode, flags, &infoRef) == errSecSuccess,
                   let info = infoRef as? [String: Any] {
                    let csFlags = (info[kSecCodeInfoFlags as String] as? UInt32) ?? 0
                    let adhocBit: UInt32 = 0x2 // kSecCodeSignatureAdhoc
                    isAdHoc = (csFlags & adhocBit) != 0

                    if let team = info[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty {
                        teamIdentifier = team
                    }
                    if let uniqueData = info[kSecCodeInfoUnique as String] as? Data, !uniqueData.isEmpty {
                        cdHashShort = uniqueData.prefix(6).map { String(format: "%02x", $0) }.joined()
                    }
                    if let reqObj = info[kSecCodeInfoDesignatedRequirement as String] {
                        let req = reqObj as! SecRequirement
                        var cfReqStr: CFString?
                        if SecRequirementCopyString(req, [], &cfReqStr) == errSecSuccess, let s = cfReqStr as? String {
                            designatedReq = s
                        }
                    }
                    if isAdHoc {
                        signatureStatus = "Ad-Hoc (CDHash changes on rebuild)"
                    } else if let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
                              let leaf = certs.first,
                              let summary = SecCertificateCopySubjectSummary(leaf) as String? {
                        signatureStatus = "Signed: \(summary)"
                    } else {
                        signatureStatus = "Signed Certificate"
                    }
                }
            }
        }

        let isTCCStable = !isAdHoc && !designatedReq.lowercased().contains("cdhash h\"")
        return PermissionDiagnosticsSnapshot(
            axTrusted: ax,
            postEventTrusted: post,
            processID: pid,
            appPath: appPath,
            bundleID: bundleID,
            appVersion: appVersion,
            signatureStatus: signatureStatus,
            teamIdentifier: teamIdentifier,
            cdHashShort: cdHashShort,
            designatedRequirement: designatedReq,
            isAdHocSigned: isAdHoc,
            isTCCStableSignature: isTCCStable
        )
    }

    // MARK: - TextDeliveryProvider

    @discardableResult
    public func captureTargetAtStart(sessionID: SessionID) async -> String? {
        let targetApp = await MainActor.run { ExternalAppFocusTracker.shared.currentOrLastExternalApp() }
        let secureNow = IsSecureEventInputEnabled()
        let pid = targetApp?.processIdentifier

        var elemIsSecure = false
        var windowSig: String? = nil
        var elemSig: String? = nil

        if AXIsProcessTrusted() {
            if let pid {
                windowSig = Self.readFocusedWindowSignature(pid: pid, timeoutSeconds: 0.025)
            }
            if let axElem = Self.readFocusedAXElementFast(timeoutSeconds: 0.025) {
                elemIsSecure = Self.isSecureAXElement(axElem)
                elemSig = Self.readElementSignature(of: axElem)
            }
        }

        guard !cancelledSessions.contains(sessionID) else {
            return nil
        }

        let bundleID = targetApp?.bundleIdentifier
        snapshots[sessionID] = TargetSnapshot(
            sessionID: sessionID,
            pid: pid,
            bundleID: bundleID,
            windowSignature: windowSig,
            elementSignature: elemSig,
            wasSecureAtStart: secureNow || elemIsSecure
        )
        return bundleID
    }

    public func clearTarget(sessionID: SessionID) async {
        snapshots.removeValue(forKey: sessionID)
        if cancelledSessions.insert(sessionID).inserted {
            cancelledOrder.append(sessionID)
            if cancelledOrder.count > 256 {
                let oldest = cancelledOrder.removeFirst()
                cancelledSessions.remove(oldest)
            }
        }
    }

    private func isSessionValidForWrite(_ sessionID: SessionID) -> Bool {
        !Task.isCancelled && !cancelledSessions.contains(sessionID) && snapshots[sessionID] != nil
    }

    public func deliver(
        text: String,
        sessionID: SessionID,
        allowClipboardFallback: Bool,
        smartSpacingEnabled: Bool = true
    ) async -> DeliveryOutcome {
        let t0 = clock.nowMilliseconds()
        defer { snapshots.removeValue(forKey: sessionID) }

        guard let snapshot = snapshots[sessionID], !cancelledSessions.contains(sessionID) else {
            return DeliveryOutcome(status: .blocked, blockReason: cancelledSessions.contains(sessionID) ? .sessionCancelled : .noActiveTargetApp, deliveryDurationMs: clock.nowMilliseconds() - t0)
        }

        // Initial target validation right at delivery entry
        let initialCheck = await evaluateLiveTarget(against: snapshot)
        let initialGate = PreWriteValidationPolicy.evaluateBeforeWrite(
            isSessionCancelled: !isSessionValidForWrite(sessionID),
            hasActiveSnapshot: snapshots[sessionID] != nil,
            targetDecision: initialCheck.decision
        )
        if case .block(let reason) = initialGate {
            return DeliveryOutcome(status: .blocked, blockReason: reason, deliveryDurationMs: clock.nowMilliseconds() - t0)
        }

        // Verify Accessibility permission before attempting insertion (never repeatedly nag if already known missing!).
        if let permBlock = PermissionPreflightPolicy.evaluate(
            axTrusted: initialCheck.axTrusted,
            postEventTrusted: true,
            requiresPostEvent: false
        ) {
            if promptThrottle.shouldPromptForMissingAccessibility(isCurrentlyTrusted: false) {
                _ = Self.isAccessibilityTrusted(promptIfNeeded: true)
            }
            return DeliveryOutcome(status: .blocked, blockReason: permBlock, deliveryDurationMs: clock.nowMilliseconds() - t0)
        } else {
            _ = promptThrottle.shouldPromptForMissingAccessibility(isCurrentlyTrusted: true)
        }

        let currentAXElement = initialCheck.focusedElement

        // Apply smart cursor-neighbor spacing ONLY when enabled and AX element is readable (<= 15ms timeout, zero blocking).
        let finalTextToInsert: String
        if smartSpacingEnabled, let elem = currentAXElement {
            let neighbors = SmartCursorSpacer.readImmediateNeighbors(of: elem)
            finalTextToInsert = SmartCursorSpacer.adjust(
                text: text,
                leftContext: neighbors.left,
                rightContext: neighbors.right
            )
        } else {
            finalTextToInsert = text
        }

        // Method 1: Direct Accessibility `kAXSelectedTextAttribute` ONLY for native Cocoa controls.
        // If `AXUIElementSetAttributeValue` returns `.success`, NEVER fall through to Clipboard + Cmd+V (zero double-paste!).
        let preferClipboard = Self.prefersClipboardDelivery(bundleID: snapshot.bundleID) || currentAXElement.map(Self.isWebContent) == true
        if !preferClipboard, let elem = currentAXElement, Self.canSetSelectedText(on: elem) {
            // Re-verify session & target RIGHT BEFORE the actual AX write!
            let preAXCheck = await evaluateLiveTarget(against: snapshot)
            let preAXGate = PreWriteValidationPolicy.evaluateBeforeWrite(
                isSessionCancelled: !isSessionValidForWrite(sessionID),
                hasActiveSnapshot: snapshots[sessionID] != nil,
                targetDecision: preAXCheck.decision
            )
            if case .block(let reason) = preAXGate {
                return DeliveryOutcome(status: .blocked, blockReason: reason, deliveryDurationMs: clock.nowMilliseconds() - t0)
            }

            let beforeLen = Self.readCharacterCount(of: elem)
            let beforeRange = Self.readSelectedRange(of: elem)
            let beforeValue = Self.readStringValueFast(of: elem)

            // Final synchronous cancellation & secure-input guard right before OS write
            guard isSessionValidForWrite(sessionID) else {
                return DeliveryOutcome(status: .blocked, blockReason: .sessionCancelled, deliveryDurationMs: clock.nowMilliseconds() - t0)
            }
            guard !IsSecureEventInputEnabled() else {
                return DeliveryOutcome(status: .blocked, blockReason: .securePasswordField, deliveryDurationMs: clock.nowMilliseconds() - t0)
            }

            let setStatus = AXUIElementSetAttributeValue(elem, kAXSelectedTextAttribute as CFString, finalTextToInsert as CFTypeRef)
            if setStatus == .success {
                try? await Task.sleep(nanoseconds: 15_000_000)
                let afterLen = Self.readCharacterCount(of: elem)
                let afterRange = Self.readSelectedRange(of: elem)
                let afterValue = Self.readStringValueFast(of: elem)

                let verifiedByLength = (beforeLen != nil && afterLen != nil && afterLen! > beforeLen!)
                let verifiedByCursor = (beforeRange != nil && afterRange != nil && afterRange!.location > beforeRange!.location)
                let verifiedBySelectionReplace = (beforeRange != nil && beforeRange!.length > 0 && afterRange != nil && afterRange!.length == 0)
                let verifiedByValueChange = (beforeValue != nil && afterValue != nil && afterValue != beforeValue)
                let verified = verifiedByLength || verifiedByCursor || verifiedBySelectionReplace || verifiedByValueChange

                switch DirectInsertionDecision.resolve(setStatusSuccess: true, verified: verified) {
                case .returnVerified:
                    return DeliveryOutcome(status: .verified, blockReason: nil, usedClipboard: false, deliveryDurationMs: clock.nowMilliseconds() - t0)
                case .returnUnverifiedDoNotFallback:
                    // Write reported `.success` but verification was inconclusive/delayed: do NOT auto-retry via Cmd+V!
                    return DeliveryOutcome(status: .unverified, blockReason: nil, usedClipboard: false, deliveryDurationMs: clock.nowMilliseconds() - t0)
                case .fallbackToClipboard:
                    break
                }
            } else if setStatus == .cannotComplete {
                // An AX timeout does not guarantee that the editor rejected the write.
                return DeliveryOutcome(status: .unverified, blockReason: .pasteVerificationFailed,
                    usedClipboard: false, deliveryDurationMs: clock.nowMilliseconds() - t0)
            }
        }

        // Method 2: Universal Reliable Clipboard (`NSPasteboard` host-only) + Clean HID `Cmd+V` (§10, §15.2, B08, B09).
        guard allowClipboardFallback else {
            return DeliveryOutcome(status: .notAttempted, blockReason: nil, usedClipboard: false, deliveryDurationMs: clock.nowMilliseconds() - t0)
        }

        guard isSessionValidForWrite(sessionID) else {
            return DeliveryOutcome(status: .blocked, blockReason: .sessionCancelled, deliveryDurationMs: clock.nowMilliseconds() - t0)
        }

        let postEventTrusted = CGPreflightPostEventAccess()
        if let postBlock = PermissionPreflightPolicy.evaluate(
            axTrusted: initialCheck.axTrusted,
            postEventTrusted: postEventTrusted,
            requiresPostEvent: true
        ) {
            if promptThrottle.shouldPromptForMissingPostEvent(isCurrentlyTrusted: false) {
                _ = CGRequestPostEventAccess()
            }
            return DeliveryOutcome(status: .blocked, blockReason: postBlock, deliveryDurationMs: clock.nowMilliseconds() - t0)
        } else {
            _ = promptThrottle.shouldPromptForMissingPostEvent(isCurrentlyTrusted: true)
        }

        // Flush any previous pending clipboard restoration right away so sequential dictations never corrupt saved clipboard (B09!).
        await flushPendingClipboardRestoreNow()

        // Wait cleanly until user releases shortcut modifiers on HID state (aborts immediately if session is cancelled/locked!).
        await waitForModifierKeysRelease(maxWaitMs: 320, sessionID: sessionID)

        // RE-VALIDATE session & target AFTER waiting for modifier release (before touching clipboard!).
        let postWaitCheck = await evaluateLiveTarget(against: snapshot)
        let postWaitGate = PreWriteValidationPolicy.evaluateBeforeWrite(
            isSessionCancelled: !isSessionValidForWrite(sessionID),
            hasActiveSnapshot: snapshots[sessionID] != nil,
            targetDecision: postWaitCheck.decision
        )
        if case .block(let reason) = postWaitGate {
            return DeliveryOutcome(status: .blocked, blockReason: reason, deliveryDurationMs: clock.nowMilliseconds() - t0)
        }
        let liveElementForVerify = postWaitCheck.focusedElement ?? currentAXElement

        let beforeLen = liveElementForVerify.flatMap(Self.readCharacterCount)
        let beforeRange = liveElementForVerify.flatMap(Self.readSelectedRange)

        // Snapshot current pasteboard contents & write transient host-only dictation text on MainActor.
        let (savedClipboard, expectedChangeCount) = await MainActor.run { () -> ([SavedClipboardItem], Int) in
            let pb = NSPasteboard.general
            let saved = Self.snapshotPasteboard(pb)
            Self.writeTransient(finalTextToInsert, to: pb)
            return (saved, pb.changeCount)
        }

        // Short 15ms settle so pasteboard daemon commits across processes before Cmd+V arrives in target app.
        try? await Task.sleep(nanoseconds: 15_000_000)

        // CRITICAL FINAL PRE-PASTE GATE immediately before HID Cmd+V dispatch:
        // 1. Re-validate live target (PID + window + element + secure field) AFTER the 15ms settle.
        let finalPrePasteCheck = await evaluateLiveTarget(against: snapshot)
        // 2. Check session validity AND pasteboard ownership as close to CGEvent.post as physically possible!
        let currentChangeCountBeforePaste = await MainActor.run { NSPasteboard.general.changeCount }
        let clipboardOwned = ClipboardGuardPolicy.shouldProceedWithPaste(
            currentChangeCount: currentChangeCountBeforePaste,
            expectedChangeCount: expectedChangeCount,
            isSessionStillValid: isSessionValidForWrite(sessionID)
        )
        let finalGate = PreWriteValidationPolicy.evaluateBeforeWrite(
            isSessionCancelled: !isSessionValidForWrite(sessionID),
            hasActiveSnapshot: snapshots[sessionID] != nil,
            targetDecision: finalPrePasteCheck.decision,
            clipboardChangeCountMatches: currentChangeCountBeforePaste == expectedChangeCount
        )
        if case .block(let reason) = finalGate {
            // Only restore clipboard if it still holds OUR transient write (never clobber newly copied user content!).
            await restorePasteboardIfUnchanged(saved: savedClipboard, expectedChangeCount: expectedChangeCount)
            return DeliveryOutcome(status: .blocked, blockReason: reason, usedClipboard: false, deliveryDurationMs: clock.nowMilliseconds() - t0)
        }
        guard clipboardOwned, isSessionValidForWrite(sessionID), !IsSecureEventInputEnabled() else {
            await restorePasteboardIfUnchanged(saved: savedClipboard, expectedChangeCount: expectedChangeCount)
            return DeliveryOutcome(status: .blocked, blockReason: .sessionCancelled, usedClipboard: false, deliveryDurationMs: clock.nowMilliseconds() - t0)
        }

        // Synthesize single clean Cmd+V keystroke via HID system state (layout-independent kVK_ANSI_V, never sends Return/Enter!).
        let posted = await Self.postCommandVCleanHID()
        guard posted else {
            await restorePasteboardIfUnchanged(saved: savedClipboard, expectedChangeCount: expectedChangeCount)
            return DeliveryOutcome(status: .failed, blockReason: .pasteEventFailed, usedClipboard: true, deliveryDurationMs: clock.nowMilliseconds() - t0)
        }

        scheduleClipboardRestore(
            saved: savedClipboard,
            expectedChangeCount: expectedChangeCount,
            delayNs: UInt64(Self.clipboardRestoreTotalDelayMs) * 1_000_000
        )

        // Most apps show the text within 80 ms. Slower web editors get up to 400 ms before the paste counts as unconfirmed.
        var pasteVerified = false
        for wait in [80, 60, 60, 100, 100] {
            try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000)
            guard let elem = liveElementForVerify else { break }
            let afterLen = Self.readCharacterCount(of: elem)
            let afterRange = Self.readSelectedRange(of: elem)
            if let b = beforeLen, let a = afterLen, a > b {
                pasteVerified = true
            } else if let br = beforeRange, let ar = afterRange, ar.location > br.location {
                pasteVerified = true
            } else if let br = beforeRange, br.length > 0, let ar = afterRange, ar.length == 0 {
                pasteVerified = true
            }
            if pasteVerified { break }
        }

        return DeliveryOutcome(
            status: pasteVerified ? .verified : .unverified,
            blockReason: nil,
            usedClipboard: true,
            deliveryDurationMs: clock.nowMilliseconds() - t0
        )
    }

    /// Live end-to-end auto-paste self-test used by Settings ("Test Auto-Paste").
    /// Uses the EXACT same clipboard snapshot + changeCount guard + HID Cmd+V + safe restore path as real dictation!
    public func runLivePasteSelfTest(sampleText: String) async -> Bool {
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            return false
        }

        await flushPendingClipboardRestoreNow()
        await waitForModifierKeysRelease(maxWaitMs: 250)

        let (savedClipboard, expectedChangeCount) = await MainActor.run { () -> ([SavedClipboardItem], Int) in
            let pb = NSPasteboard.general
            let saved = Self.snapshotPasteboard(pb)
            Self.writeTransient(sampleText, to: pb)
            return (saved, pb.changeCount)
        }

        try? await Task.sleep(nanoseconds: 15_000_000)
        let currentCount = await MainActor.run { NSPasteboard.general.changeCount }
        guard ClipboardGuardPolicy.shouldProceedWithPaste(currentChangeCount: currentCount, expectedChangeCount: expectedChangeCount) else {
            return false
        }

        let posted = await Self.postCommandVCleanHID()
        scheduleClipboardRestore(
            saved: savedClipboard,
            expectedChangeCount: expectedChangeCount,
            delayNs: UInt64(Self.clipboardRestoreTotalDelayMs) * 1_000_000
        )
        return posted
    }

    // MARK: - Live Target Re-Validation

    private func evaluateLiveTarget(against snapshot: TargetSnapshot) async -> (decision: TargetGuardDecision, axTrusted: Bool, focusedElement: AXUIElement?) {
        let currentFrontApp = await MainActor.run { NSWorkspace.shared.frontmostApplication }
        let currentPID = currentFrontApp?.processIdentifier
        let isSecureInputNow = IsSecureEventInputEnabled()

        let axTrusted = AXIsProcessTrusted()
        let currentWindowSig: String? = (axTrusted && currentPID != nil)
            ? Self.readFocusedWindowSignature(pid: currentPID!, timeoutSeconds: 0.025)
            : nil
        let currentAXElement: AXUIElement? = axTrusted ? Self.readFocusedAXElementFast(timeoutSeconds: 0.025) : nil
        let isCurrentElemSecure = currentAXElement.map(Self.isSecureAXElement) ?? false
        let currentElemSig = currentAXElement.flatMap(Self.readElementSignature)

        let decision = TargetGuardPolicy.evaluate(
            originalPID: snapshot.pid,
            currentPID: currentPID,
            originalWindowSignature: snapshot.windowSignature,
            currentWindowSignature: currentWindowSig,
            originalElementSignature: snapshot.elementSignature,
            currentElementSignature: currentElemSig,
            wasSecureAtStart: snapshot.wasSecureAtStart,
            isSecureInputEnabledNow: isSecureInputNow,
            isCurrentAXElementSecure: isCurrentElemSecure
        )
        return (decision, axTrusted, currentAXElement)
    }

    // MARK: - Clipboard Ownership & Safe Restoration (§15.2, B09)

    /// Text that is on the clipboard only until the target app has read it.
    /// Clipboard managers leave out a copy that carries the standard type (nspasteboard.org).
    @MainActor static func writeTransient(_ text: String, to pb: NSPasteboard) {
        _ = pb.prepareForNewContents(with: [.currentHostOnly])
        pb.setString(text, forType: .string)
        pb.setData(Data([1]), forType: transientPasteboardType)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    }

    private static func snapshotPasteboard(_ pb: NSPasteboard) -> [SavedClipboardItem] {
        guard let items = pb.pasteboardItems else { return [] }
        var saved: [SavedClipboardItem] = []
        for item in items {
            if item.types.contains(transientPasteboardType) { continue }
            var pairs: [(NSPasteboard.PasteboardType, Data)] = []
            for t in item.types {
                if let data = item.data(forType: t) {
                    pairs.append((t, data))
                }
            }
            if !pairs.isEmpty {
                saved.append(SavedClipboardItem(typesAndData: pairs))
            }
        }
        return saved
    }

    private func scheduleClipboardRestore(saved: [SavedClipboardItem], expectedChangeCount: Int, delayNs: UInt64) {
        pendingClipboardRestoreTask?.cancel()
        pendingSavedClipboard = saved
        pendingExpectedChangeCount = expectedChangeCount

        pendingClipboardRestoreTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled else { return }
            await self?.flushPendingClipboardRestoreNow()
        }
    }

    public func flushPendingClipboardRestoreNow() async {
        pendingClipboardRestoreTask?.cancel()
        pendingClipboardRestoreTask = nil
        guard let saved = pendingSavedClipboard, let expected = pendingExpectedChangeCount else { return }
        pendingSavedClipboard = nil
        pendingExpectedChangeCount = nil
        await restorePasteboardIfUnchanged(saved: saved, expectedChangeCount: expected)
    }

    private func restorePasteboardIfUnchanged(saved: [SavedClipboardItem], expectedChangeCount: Int) async {
        await MainActor.run {
            let pb = NSPasteboard.general
            // Critical B09 guard: Only restore if nothing touched the clipboard since our transient write!
            guard ClipboardGuardPolicy.shouldRestoreClipboard(
                currentChangeCount: pb.changeCount,
                expectedChangeCount: expectedChangeCount
            ) else { return }
            pb.clearContents()
            guard !saved.isEmpty else { return }
            var restoredItems: [NSPasteboardItem] = []
            for s in saved {
                let item = NSPasteboardItem()
                for (t, data) in s.typesAndData {
                    item.setData(data, forType: t)
                }
                restoredItems.append(item)
            }
            pb.writeObjects(restoredItems)
        }
    }

    // MARK: - Low-Level AX & Clean HID CGEvent Utilities

    private func waitForModifierKeysRelease(maxWaitMs: Int, sessionID: SessionID? = nil) async {
        let stepMs = 10
        var waited = 0
        let heldModifiers: CGEventFlags = [
            .maskAlternate,
            .maskControl,
            .maskShift,
            .maskCommand,
            .maskSecondaryFn
        ]
        while waited < maxWaitMs {
            if let sid = sessionID, !isSessionValidForWrite(sid) {
                return
            }
            let flags = CGEventSource.flagsState(.hidSystemState)
            if flags.intersection(heldModifiers).isEmpty {
                if waited > 0 {
                    try? await Task.sleep(nanoseconds: 15_000_000)
                }
                return
            }
            try? await Task.sleep(nanoseconds: UInt64(stepMs) * 1_000_000)
            waited += stepMs
        }
    }

    /// Posts a single clean Cmd+V keyDown+keyUp pair via HID system state using physical `kVK_ANSI_V`
    /// (works identically under HE, RU, and EN keyboard layouts without switching input sources and without Enter).
    private static func postCommandVCleanHID() async -> Bool {
        let source = CGEventSource(stateID: .hidSystemState) ?? CGEventSource(stateID: .privateState)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
            return false
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 12_000_000)
        keyUp.post(tap: .cghidEventTap)
        return true
    }

    private static func readFocusedWindowSignature(pid: pid_t, timeoutSeconds: Float) -> String? {
        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElem, timeoutSeconds)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winObj = winRef else {
            return nil
        }
        let winElem = (winObj as! AXUIElement)
        AXUIElementSetMessagingTimeout(winElem, timeoutSeconds)

        var parts: [String] = []
        var titleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(winElem, kAXTitleAttribute as CFString, &titleRef) == .success,
           let title = titleRef as? String, !title.isEmpty {
            parts.append(title)
        }
        var docRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(winElem, kAXDocumentAttribute as CFString, &docRef) == .success,
           let doc = docRef as? String, !doc.isEmpty {
            parts.append(doc)
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " | ")
    }

    private static func readElementSignature(of elem: AXUIElement) -> String? {
        var parts: [String] = []
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(elem, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String, !role.isEmpty {
            parts.append(role)
        }
        var idRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(elem, kAXIdentifierAttribute as CFString, &idRef) == .success,
           let ident = idRef as? String, !ident.isEmpty {
            parts.append("id:\(ident)")
        }
        var descRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(elem, kAXDescriptionAttribute as CFString, &descRef) == .success,
           let desc = descRef as? String, !desc.isEmpty {
            parts.append("desc:\(desc)")
        }
        // Only treat element signature as discriminative when we have a role plus an identifier or description
        // (avoids false positives in web apps where anonymous AXWebArea / AXTextArea nodes regenerate).
        guard parts.count >= 2 else { return nil }
        return parts.joined(separator: "|")
    }

    private static func readFocusedAXElementFast(timeoutSeconds: Float) -> AXUIElement? {
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, timeoutSeconds)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let elemRef = ref else {
            return nil
        }
        let elem = (elemRef as! AXUIElement)
        AXUIElementSetMessagingTimeout(elem, timeoutSeconds)
        return elem
    }

    private static func isSecureAXElement(_ elem: AXUIElement) -> Bool {
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(elem, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String,
           role == "AXSecureTextField" {
            return true
        }
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(elem, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String,
           subrole == "AXSecureTextField" {
            return true
        }
        return false
    }

    /// Web fields (Chromium, Electron, WebKit) can answer "success" to a direct write and ignore it.
    static func isWebContent(attributes: [String]) -> Bool {
        attributes.contains { $0 == "ChromeAXNodeId" || $0 == "AXDOMIdentifier" || $0 == "AXDOMClassList" }
    }

    private static func isWebContent(_ elem: AXUIElement) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyAttributeNames(elem, &names) == .success else { return false }
        return isWebContent(attributes: names as? [String] ?? [])
    }

    private static func canSetSelectedText(on elem: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        let err = AXUIElementIsAttributeSettable(elem, kAXSelectedTextAttribute as CFString, &settable)
        return err == .success && settable.boolValue
    }

    private static func readCharacterCount(of elem: AXUIElement) -> Int? {
        var countRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(elem, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
           let num = countRef as? NSNumber {
            return num.intValue
        }
        var valRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(elem, kAXValueAttribute as CFString, &valRef) == .success,
           let str = valRef as? String {
            return str.utf16.count
        }
        return nil
    }

    private static func readStringValueFast(of elem: AXUIElement) -> String? {
        var valRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(elem, kAXValueAttribute as CFString, &valRef) == .success,
           let str = valRef as? String, str.count <= 4096 {
            return str
        }
        return nil
    }

    private static func readSelectedRange(of elem: AXUIElement) -> CFRange? {
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let axVal = rangeRef,
              CFGetTypeID(axVal) == AXValueGetTypeID() else {
            return nil
        }
        var cfRange = CFRange()
        if AXValueGetValue(axVal as! AXValue, .cfRange, &cfRange) {
            return cfRange
        }
        return nil
    }

    public static func prefersClipboardDelivery(bundleID: String?) -> Bool {
        guard let b = bundleID?.lowercased() else { return true }
        // Web-backed chat editors may advertise AXSelectedText without updating the draft.
        // Decide before writing so a single dictation can never be sent twice.
        if ["com.openai.codex", "com.openai.chat", "com.openai.chatgpt", "com.google.geminimacos",
            "com.google.gemini"].contains(b) { return true }
        let clipboardPreferredSubstrings = [
            "com.google.chrome",
            "com.apple.safari",
            "com.apple.mobilesms",
            "com.apple.mail",
            "com.microsoft.vscode",
            "com.microsoft.edgemac",
            "com.todesktop",
            "com.cursor",
            "com.electron",
            "antigravity",
            "net.whatsapp",
            "whatsapp",
            "ru.keepcoder.telegram",
            "telegram",
            "com.tinyspeck.slackmacgap",
            "com.hnc.discord",
            "org.mozilla.firefox",
            "company.thebrowser.browser",
            "com.brave.browser",
            "md.obsidian",
            "notion.id",
            "com.figma",
            "com.linear",
            "us.zoom.xos",
            "com.apple.terminal",
            "com.googlecode.iterm2",
            "dev.warp.warp-stable"
        ]
        return clipboardPreferredSubstrings.contains { b.contains($0) }
    }
}
