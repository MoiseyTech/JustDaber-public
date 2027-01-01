import Foundation

public struct RecoveredDictation: Sendable, Equatable {
    public let sessionID: SessionID
    public let rawText: String
    public let processedText: String
    public let languageUsed: DictationLanguageMode
    public let deliveryStatus: DeliveryStatus
    public let blockReason: DeliveryBlockReason?
    public let createdAtMs: Double
    public let expiresAtMs: Double
    public let audioRetryExpiresAtMs: Double?

    public init(
        sessionID: SessionID,
        rawText: String,
        processedText: String,
        languageUsed: DictationLanguageMode = .hebrew,
        deliveryStatus: DeliveryStatus,
        blockReason: DeliveryBlockReason?,
        createdAtMs: Double,
        expiresAtMs: Double,
        audioRetryExpiresAtMs: Double? = nil
    ) {
        self.sessionID = sessionID
        self.rawText = rawText
        self.processedText = processedText
        self.languageUsed = languageUsed
        self.deliveryStatus = deliveryStatus
        self.blockReason = blockReason
        self.createdAtMs = createdAtMs
        self.expiresAtMs = expiresAtMs
        self.audioRetryExpiresAtMs = audioRetryExpiresAtMs
    }
}

/// Ephemeral RAM-only store for the single most recent dictation (§14.2 #1, #8, §15.3).
/// Never writes transcripts or audio to disk. Automatically expires and clears on screen lock or new dictation.
public actor RecoveryStore {
    private let clock: MonotonicClockProtocol
    private var latest: RecoveredDictation?
    private var transientAudioSamples: [Float]?
    private var transientAudioExpiresAtMs: Double?
    private var expiryTask: Task<Void, Never>?
    private var audioExpiryTask: Task<Void, Never>?
    private var revokedSessionIDs: Set<SessionID> = []
    private var revokedOrder: [SessionID] = []
    private var lockGeneration: UInt64 = 0

    public init(clock: MonotonicClockProtocol = SystemMonotonicClock()) {
        self.clock = clock
    }

    public func currentLockGeneration() -> UInt64 {
        lockGeneration
    }

    public func invalidateSession(_ sessionID: SessionID) {
        if revokedSessionIDs.insert(sessionID).inserted {
            revokedOrder.append(sessionID)
            if revokedOrder.count > 256 {
                let oldest = revokedOrder.removeFirst()
                revokedSessionIDs.remove(oldest)
            }
        }
        if latest?.sessionID == sessionID {
            clear()
        }
    }

    public func clearAndInvalidateAll() {
        lockGeneration &+= 1
        clear()
    }

    public func store(
        sessionID: SessionID,
        rawText: String,
        processedText: String,
        languageUsed: DictationLanguageMode = .hebrew,
        deliveryStatus: DeliveryStatus,
        blockReason: DeliveryBlockReason?,
        ttlSeconds: Int,
        strictZeroRetention: Bool,
        retryAudioSamples: [Float]? = nil,
        audioTTLSeconds: Int = 0,
        expectedLockGeneration: UInt64? = nil
    ) {
        // Reject writes from cancelled/revoked sessions or from before a screen-lock wipe (B05, B07).
        if revokedSessionIDs.contains(sessionID) {
            return
        }
        if let expectedGen = expectedLockGeneration, expectedGen != lockGeneration {
            return
        }

        expiryTask?.cancel()
        expiryTask = nil
        audioExpiryTask?.cancel()
        audioExpiryTask = nil
        transientAudioSamples = nil
        transientAudioExpiresAtMs = nil

        // In strict zero-retention mode, once delivery succeeded we keep nothing in RAM (§15.3).
        if strictZeroRetention && deliveryStatus == .verified {
            latest = nil
            return
        }

        guard !processedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            latest = nil
            return
        }

        let effectiveTTL = max(ttlSeconds, deliveryStatus == .verified ? 0 : 60)
        guard effectiveTTL > 0 else {
            latest = nil
            return
        }

        let now = clock.nowMilliseconds()
        let expires = now + Double(effectiveTTL) * 1000.0

        var audioExpires: Double? = nil
        if let samples = retryAudioSamples, !samples.isEmpty, audioTTLSeconds > 0 {
            let clampedAudioTTL = min(30, audioTTLSeconds)
            let aExp = now + Double(clampedAudioTTL) * 1000.0
            transientAudioSamples = samples
            transientAudioExpiresAtMs = aExp
            audioExpires = aExp

            audioExpiryTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(clampedAudioTTL) * 1_000_000_000)
                guard !Task.isCancelled else { return }
                await self?.purgeAudioIfExpired()
            }
        }

        latest = RecoveredDictation(
            sessionID: sessionID,
            rawText: rawText,
            processedText: processedText,
            languageUsed: languageUsed,
            deliveryStatus: deliveryStatus,
            blockReason: blockReason,
            createdAtMs: now,
            expiresAtMs: expires,
            audioRetryExpiresAtMs: audioExpires
        )

        expiryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(effectiveTTL) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.purgeIfExpired()
        }
    }

    public func current() -> RecoveredDictation? {
        guard let item = latest else { return nil }
        let now = clock.nowMilliseconds()
        if now >= item.expiresAtMs {
            clear()
            return nil
        }
        if let aExp = transientAudioExpiresAtMs, now >= aExp {
            transientAudioSamples = nil
            transientAudioExpiresAtMs = nil
        }
        let activeAudioExp = (transientAudioSamples != nil) ? transientAudioExpiresAtMs : nil
        if item.audioRetryExpiresAtMs != activeAudioExp {
            let updated = RecoveredDictation(
                sessionID: item.sessionID,
                rawText: item.rawText,
                processedText: item.processedText,
                languageUsed: item.languageUsed,
                deliveryStatus: item.deliveryStatus,
                blockReason: item.blockReason,
                createdAtMs: item.createdAtMs,
                expiresAtMs: item.expiresAtMs,
                audioRetryExpiresAtMs: activeAudioExp
            )
            latest = updated
            return updated
        }
        return item
    }

    public func currentRetryAudioSamples() -> [Float]? {
        guard let samples = transientAudioSamples, let exp = transientAudioExpiresAtMs else { return nil }
        if clock.nowMilliseconds() >= exp {
            transientAudioSamples = nil
            transientAudioExpiresAtMs = nil
            return nil
        }
        return samples
    }

    @discardableResult
    public func clearIfCurrent(_ id: SessionID) -> Bool {
        guard latest?.sessionID == id else { return false }
        clear()
        return true
    }

    public func clearTransientAudio() {
        audioExpiryTask?.cancel()
        audioExpiryTask = nil
        transientAudioSamples = nil
        transientAudioExpiresAtMs = nil
        if let item = latest {
            latest = RecoveredDictation(
                sessionID: item.sessionID,
                rawText: item.rawText,
                processedText: item.processedText,
                languageUsed: item.languageUsed,
                deliveryStatus: item.deliveryStatus,
                blockReason: item.blockReason,
                createdAtMs: item.createdAtMs,
                expiresAtMs: item.expiresAtMs,
                audioRetryExpiresAtMs: nil
            )
        }
    }

    public func clear() {
        expiryTask?.cancel()
        expiryTask = nil
        audioExpiryTask?.cancel()
        audioExpiryTask = nil
        transientAudioSamples = nil
        transientAudioExpiresAtMs = nil
        latest = nil
    }

    private func purgeAudioIfExpired() {
        guard let exp = transientAudioExpiresAtMs else { return }
        if clock.nowMilliseconds() >= exp {
            clearTransientAudio()
        }
    }

    private func purgeIfExpired() {
        guard let item = latest else { return }
        if clock.nowMilliseconds() >= item.expiresAtMs {
            clear()
        }
    }
}

/// Local-only timing metrics store (§11.1, §15.3, B16). Never stores audio, transcript words, app window titles, or clipboard contents.
public actor MetricsStore {
    private var records: [SessionMetricRecord] = []
    private let maxRecords = 200

    public init() {}

    public func record(_ entry: SessionMetricRecord) {
        records.append(entry)
        if records.count > maxRecords {
            records.removeFirst(records.count - maxRecords)
        }
    }

    public func allRecords() -> [SessionMetricRecord] {
        records
    }

    public func clear() {
        records.removeAll()
    }

    /// Nearest-rank percentile per §11.2.
    public static func nearestRankPercentile(sorted: [Double], percentile: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int(ceil((percentile / 100.0) * Double(sorted.count)))
        let index = max(0, min(sorted.count - 1, rank - 1))
        return sorted[index]
    }

    public func exportCSV() -> String {
        var lines = [
            "session_id,language,model_id,is_warm,audio_ms,start_to_first_sample_ms,stop_drain_ms,final_decode_ms,text_process_ms,delivery_ms,stop_to_request_ms,stop_to_done_ms,draft_lag_ms,delivery_status,capture_gap"
        ]
        for r in records {
            lines.append(
                "\(r.sessionID.uuidString),\(r.languageMode),\(r.modelID),\(r.isWarm),\(String(format: "%.1f", r.audioDurationMs)),\(String(format: "%.1f", r.startToFirstSampleMs)),\(String(format: "%.1f", r.stopDrainMs)),\(String(format: "%.1f", r.finalDecodeMs)),\(String(format: "%.1f", r.textProcessMs)),\(String(format: "%.1f", r.deliveryMs)),\(String(format: "%.1f", r.stopToRequestMs)),\(String(format: "%.1f", r.stopToDoneMs)),\(String(format: "%.1f", r.draftLagAtStopMs)),\(r.deliveryStatus),\(r.hadCaptureGap)"
            )
        }
        return lines.joined(separator: "\n")
    }
}
