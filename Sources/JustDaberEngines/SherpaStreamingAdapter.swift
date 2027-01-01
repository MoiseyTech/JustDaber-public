import Foundation
import CSherpaOnnx
import JustDaberCore

/// Native `sherpa-onnx` (`v2.0.4`) C-API streaming transducer adapter for **Track B Hebrew Streaming Zipformer2** (§7.3).
/// Decodes 1.28s chunks online as frames arrive during speech, and on `finish()` flushes with 1.5s (24,000 samples)
/// of in-memory zero padding (zero `sleep`!), finishing within ~15-40ms after Stop!
public actor SherpaStreamingAdapter: ASRAdapter {
    public nonisolated let capabilities = ASRCapabilities(
        engine: .sherpaOnnxZipformer2,
        supportsStreaming: true,
        supportsAutoLanguage: false,
        supportsInitialPrompt: false,
        supportedLanguages: [.hebrew]
    )

    private static let tailFlushZeroPadding = [Float](repeating: 0, count: 24_000) // 1.5s @ 16kHz in memory (§7.3)

    private let serialQueue = DispatchQueue(label: "local.justdaber.JustDaber.sherpaSerial", qos: .userInitiated)
    private let clock: MonotonicClockProtocol

    private var recognizerPtr: OpaquePointer?
    private var activeStreamPtr: OpaquePointer?
    private var descriptor: ModelDescriptor?
    private var warm: Bool = false

    private var currentSessionID: SessionID?
    private var processedSamples: Int64 = 0
    private var hadSpeechFrames: Bool = false
    private var latestPartialText: String = ""

    public init(clock: MonotonicClockProtocol = SystemMonotonicClock()) {
        self.clock = clock
    }

    deinit {
        if let stream = activeStreamPtr {
            SherpaOnnxDestroyOnlineStream(stream)
        }
        if let rec = recognizerPtr {
            SherpaOnnxDestroyOnlineRecognizer(rec)
        }
    }

    public var loadedModel: ModelDescriptor? {
        descriptor
    }

    public var isWarm: Bool {
        warm && recognizerPtr != nil
    }

    public func validate(_ descriptor: ModelDescriptor) async throws -> ModelDescriptor {
        guard descriptor.engine == .sherpaOnnxZipformer2 else {
            throw ModelRegistryError.unsupportedFormat("המודל אינו מיועד למנוע הזורם sherpa-onnx.")
        }
        let folder = URL(fileURLWithPath: descriptor.folderPath, isDirectory: true)
        var missing: [String] = []
        for spec in descriptor.files {
            let p = folder.appendingPathComponent(spec.relativePath).path
            if !FileManager.default.fileExists(atPath: p) {
                missing.append(spec.relativePath)
            }
        }
        if !missing.isEmpty {
            throw ModelRegistryError.missingFiles(missing)
        }
        return descriptor
    }

    public func load(_ model: ModelDescriptor) async throws {
        _ = try await validate(model)
        await unload()

        let folder = URL(fileURLWithPath: model.folderPath, isDirectory: true)
        guard let encSpec = model.files.first(where: { $0.relativePath.contains("encoder") }),
              let decSpec = model.files.first(where: { $0.relativePath.contains("decoder") }),
              let joinSpec = model.files.first(where: { $0.relativePath.contains("joiner") }),
              let tokSpec = model.files.first(where: { $0.relativePath == "tokens.txt" }) else {
            throw ModelRegistryError.unsupportedFormat("חסרים קובצי encoder/decoder/joiner/tokens בתיקיית המודל הזורם.")
        }

        let encPath = folder.appendingPathComponent(encSpec.relativePath).path
        let decPath = folder.appendingPathComponent(decSpec.relativePath).path
        let joinPath = folder.appendingPathComponent(joinSpec.relativePath).path
        let tokPath = folder.appendingPathComponent(tokSpec.relativePath).path

        let created: OpaquePointer? = await withCheckedContinuation { continuation in
            serialQueue.async {
                let ptr = encPath.withCString { cEnc in
                    decPath.withCString { cDec in
                        joinPath.withCString { cJoin in
                            tokPath.withCString { cTok in
                                "cpu".withCString { cProvider in
                                    "zipformer2".withCString { cModelType in
                                        "greedy_search".withCString { cDecodeMethod in
                                            var cfg = SherpaOnnxOnlineRecognizerConfig()
                                            memset(&cfg, 0, MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.size)
                                            cfg.feat_config.sample_rate = 16000
                                            cfg.feat_config.feature_dim = 80
                                            cfg.model_config.transducer.encoder = cEnc
                                            cfg.model_config.transducer.decoder = cDec
                                            cfg.model_config.transducer.joiner = cJoin
                                            cfg.model_config.tokens = cTok
                                            cfg.model_config.num_threads = 4
                                            cfg.model_config.provider = cProvider
                                            cfg.model_config.debug = 0
                                            cfg.model_config.model_type = cModelType
                                            cfg.decoding_method = cDecodeMethod
                                            cfg.enable_endpoint = 0
                                            return SherpaOnnxCreateOnlineRecognizer(&cfg)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                continuation.resume(returning: ptr)
            }
        }

        guard let ptr = created else {
            throw ModelRegistryError.loadValidationFailed("SherpaOnnxCreateOnlineRecognizer החזיר NULL")
        }

        self.recognizerPtr = ptr
        self.descriptor = model
        self.warm = false
    }

    public func warmUp() async throws {
        guard let rec = recognizerPtr else {
            throw ModelRegistryError.loadValidationFailed("מודל Zipformer2 טרם נטען")
        }
        if warm { return }

        await withCheckedContinuation { continuation in
            serialQueue.async {
                if let stream = SherpaOnnxCreateOnlineStream(rec) {
                    let zeros = [Float](repeating: 0, count: 22000)
                    zeros.withUnsafeBufferPointer { buf in
                        SherpaOnnxOnlineStreamAcceptWaveform(stream, 16000, buf.baseAddress, Int32(buf.count))
                    }
                    SherpaOnnxOnlineStreamInputFinished(stream)
                    while SherpaOnnxIsOnlineStreamReady(rec, stream) != 0 {
                        SherpaOnnxDecodeOnlineStream(rec, stream)
                    }
                    SherpaOnnxDestroyOnlineStream(stream)
                }
                continuation.resume(returning: ())
            }
        }
        warm = true
    }

    public func begin(_ session: SessionID, options: DecodeOptions) async throws {
        guard let rec = recognizerPtr else {
            throw ModelRegistryError.loadValidationFailed("מודל Zipformer2 אינו טעון")
        }
        destroyActiveStreamSync()

        let newStream: OpaquePointer? = await withCheckedContinuation { continuation in
            serialQueue.async {
                continuation.resume(returning: SherpaOnnxCreateOnlineStream(rec))
            }
        }
        guard let stream = newStream else {
            throw ModelRegistryError.loadValidationFailed("יצירת זרם תמלול נכשלה")
        }
        self.activeStreamPtr = stream
        self.currentSessionID = session
        self.processedSamples = 0
        self.hadSpeechFrames = false
        self.latestPartialText = ""
    }

    public func consume(_ chunk: AudioChunk, session: SessionID) async throws -> PartialResult? {
        guard currentSessionID == session,
              let rec = recognizerPtr,
              let stream = activeStreamPtr else {
            return nil
        }

        if chunk.isSpeechFrame {
            hadSpeechFrames = true
        }

        let samples = chunk.samples
        let textSnapshot: String = await withCheckedContinuation { continuation in
            serialQueue.async {
                samples.withUnsafeBufferPointer { buf in
                    SherpaOnnxOnlineStreamAcceptWaveform(stream, 16000, buf.baseAddress, Int32(buf.count))
                }
                while SherpaOnnxIsOnlineStreamReady(rec, stream) != 0 {
                    SherpaOnnxDecodeOnlineStream(rec, stream)
                }
                var currentText = ""
                if let res = SherpaOnnxGetOnlineStreamResult(rec, stream) {
                    if let cStr = res.pointee.text {
                        currentText = String(cString: cStr).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    SherpaOnnxDestroyOnlineRecognizerResult(res)
                }
                continuation.resume(returning: currentText)
            }
        }

        guard currentSessionID == session else { return nil }
        processedSamples = chunk.endSample
        latestPartialText = textSnapshot
        warm = true

        return PartialResult(
            sessionID: session,
            stablePrefix: textSnapshot,
            tentativeTail: "",
            processedEndSample: chunk.endSample
        )
    }

    public func finish(_ session: SessionID, endSample: Int64) async throws -> ASRResult {
        guard currentSessionID == session,
              let rec = recognizerPtr,
              let stream = activeStreamPtr else {
            return ASRResult(sessionID: session, rawText: "", coveredEndSample: endSample, detectedLanguage: "he", hadSpeechActivity: false, decodeDurationMs: 0)
        }

        let hadSpeech = hadSpeechFrames
        let t0 = clock.nowMilliseconds()

        // Detach stream pointer so cancel/new session cannot double-free it
        self.activeStreamPtr = nil
        self.currentSessionID = nil

        if !hadSpeech {
            await withCheckedContinuation { continuation in
                serialQueue.async {
                    SherpaOnnxDestroyOnlineStream(stream)
                    continuation.resume(returning: ())
                }
            }
            return ASRResult(sessionID: session, rawText: "", coveredEndSample: endSample, detectedLanguage: "he", hadSpeechActivity: false, decodeDurationMs: 0)
        }

        let padding = Self.tailFlushZeroPadding
        let finalText: String = await withCheckedContinuation { continuation in
            serialQueue.async {
                // Append 1.5s (24,000 samples) zero-padding instantly in RAM and mark inputFinished (§7.3).
                padding.withUnsafeBufferPointer { buf in
                    SherpaOnnxOnlineStreamAcceptWaveform(stream, 16000, buf.baseAddress, Int32(buf.count))
                }
                SherpaOnnxOnlineStreamInputFinished(stream)
                while SherpaOnnxIsOnlineStreamReady(rec, stream) != 0 {
                    SherpaOnnxDecodeOnlineStream(rec, stream)
                }
                var out = ""
                if let res = SherpaOnnxGetOnlineStreamResult(rec, stream) {
                    if let cStr = res.pointee.text {
                        out = String(cString: cStr).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    SherpaOnnxDestroyOnlineRecognizerResult(res)
                }
                SherpaOnnxDestroyOnlineStream(stream)
                continuation.resume(returning: out)
            }
        }

        let decodeMs = max(0, clock.nowMilliseconds() - t0)
        warm = true

        return ASRResult(
            sessionID: session,
            rawText: finalText,
            coveredEndSample: endSample,
            detectedLanguage: "he",
            hadSpeechActivity: !finalText.isEmpty,
            decodeDurationMs: decodeMs,
            draftLagAtStopMs: 0
        )
    }

    public func cancel(sessionID: SessionID) async {
        guard currentSessionID == sessionID else { return }
        currentSessionID = nil
        destroyActiveStreamSync()
    }

    public func unload() async {
        currentSessionID = nil
        destroyActiveStreamSync()
        let recToFree = recognizerPtr
        recognizerPtr = nil
        descriptor = nil
        warm = false

        if let rec = recToFree {
            await withCheckedContinuation { continuation in
                serialQueue.async {
                    SherpaOnnxDestroyOnlineRecognizer(rec)
                    continuation.resume(returning: ())
                }
            }
        }
    }

    private func destroyActiveStreamSync() {
        if let stream = activeStreamPtr {
            activeStreamPtr = nil
            serialQueue.sync {
                SherpaOnnxDestroyOnlineStream(stream)
            }
        }
    }
}
