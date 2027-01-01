import Foundation
import CryptoKit
import JustDaberCore

public enum ModelRegistryError: LocalizedError {
    case modelNotFound(String)
    case missingFiles([String])
    case corruptedFile(String)
    case unsupportedFormat(String)
    case loadValidationFailed(String)
    case insufficientDiskSpace

    public var errorDescription: String? {
        switch self {
        case .modelNotFound(let id):
            return "Requested model not found in catalog (\(id))."
        case .missingFiles(let files):
            return "Model files missing on disk: \(files.joined(separator: ", "))."
        case .corruptedFile(let file):
            return "Model file is corrupted or incomplete: \(file)."
        case .unsupportedFormat(let detail):
            return "Unsupported model format: \(detail)"
        case .loadValidationFailed(let detail):
            return "Model load check failed: \(detail)"
        case .insufficientDiskSpace:
            return "Not enough free disk space to import model."
        }
    }
}

public struct ModelHealthStatus: Sendable, Equatable {
    public let descriptor: ModelDescriptor
    public let isInstalled: Bool
    public let isHealthy: Bool
    public let statusMessageHebrew: String

    public init(descriptor: ModelDescriptor, isInstalled: Bool, isHealthy: Bool, statusMessageHebrew: String) {
        self.descriptor = descriptor
        self.isInstalled = isInstalled
        self.isHealthy = isHealthy
        self.statusMessageHebrew = statusMessageHebrew
    }
}

/// Manages the local verified catalog under `~/Library/Application Support/local.justdaber.JustDaber/Models/`
/// plus safe custom model import with magic-header & integrity validation (§6, B12).
public actor ModelRegistry {
    private let modelsRoot: URL
    private var customDescriptors: [ModelDescriptor] = []
    private let customCatalogURL: URL

    public init(modelsRoot: URL = SettingsStore.defaultModelsDirectory) {
        self.modelsRoot = modelsRoot
        try? FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
        self.customCatalogURL = modelsRoot.appendingPathComponent("custom_models.json")
        if let data = try? Data(contentsOf: customCatalogURL),
           let loaded = try? JSONDecoder().decode([ModelDescriptor].self, from: data) {
            self.customDescriptors = loaded
        }
    }

    public func builtInCatalog() -> [ModelDescriptor] {
        [
            ModelDescriptor(
                id: "ivrit-turbo-f16",
                displayNameHebrew: "ivrit.ai Turbo · full size",
                version: "v3-turbo-ggml",
                engine: .whisperCpp,
                architecture: "whisper-large-v3-turbo",
                files: [
                    ModelFileSpec(
                        relativePath: "ggml-model.bin",
                        expectedBytes: 1_624_555_275,
                        expectedSHA256: "c8090411113357097bfafc2b8e228ec1639fa7f5fe4ecb5d054ac0ccef8641b1"
                    )
                ],
                sourceURL: "https://huggingface.co/ivrit-ai/whisper-large-v3-turbo-ggml",
                license: "Apache-2.0",
                supportedLanguages: [.hebrew],
                quantization: "F16",
                isVerifiedSource: true,
                folderPath: modelsRoot.appendingPathComponent("ivrit-turbo-f16").path
            ),
            ModelDescriptor(
                id: AppSettings.compactHebrewModelID,
                displayNameHebrew: "ivrit.ai Turbo · compact",
                version: "v3-turbo-q8_0", engine: .whisperCpp, architecture: "whisper-large-v3-turbo",
                files: [ModelFileSpec(relativePath: "ggml-model-q8_0.bin", expectedBytes: 874_188_075,
                    expectedSHA256: "123a936e686b06d45b52dc1790251a1418841352ca94079ae643d57893ffc9a6")],
                // Made locally from ivrit-turbo-f16 by Scripts/make_compact_model.sh.
                sourceURL: "https://huggingface.co/ivrit-ai/whisper-large-v3-turbo-ggml",
                license: "Apache-2.0", supportedLanguages: [.hebrew], quantization: "Q8_0",
                isVerifiedSource: true,
                folderPath: modelsRoot.appendingPathComponent(AppSettings.compactHebrewModelID).path
            ),
            ModelDescriptor(
                id: "ivrit-large-v3-f16",
                displayNameHebrew: "ivrit.ai Large v3 · slower",
                version: "v3-ggml", engine: .whisperCpp, architecture: "whisper-large-v3",
                files: [ModelFileSpec(relativePath: "ggml-model.bin", expectedBytes: 3_095_033_483,
                    expectedSHA256: "09e66ec67b2e00c6933afab6684cbf78fe023e8ad153c1848f62000e4335a07f")],
                sourceURL: "https://huggingface.co/ivrit-ai/whisper-large-v3-ggml",
                license: "Apache-2.0", supportedLanguages: [.hebrew], quantization: "F16",
                isVerifiedSource: true,
                folderPath: modelsRoot.appendingPathComponent("ivrit-large-v3-f16").path
            ),
            ModelDescriptor(
                id: "zipformer2-he-sherpa-int8",
                displayNameHebrew: "ivrit.ai Zipformer · fastest",
                version: "66m-int8",
                engine: .sherpaOnnxZipformer2,
                architecture: "zipformer2-transducer",
                files: [
                    ModelFileSpec(
                        relativePath: "encoder.int8.onnx",
                        expectedBytes: 70_478_964,
                        expectedSHA256: "6c6febcb74a09435315a1d872a6539f6e7fc2c333533f14c74edc0e85c49ffcd"
                    ),
                    ModelFileSpec(
                        relativePath: "decoder.int8.onnx",
                        expectedBytes: 1_049_105,
                        expectedSHA256: "feb03e7c8aa761593a9284a6fa1e91259be3702de75f630062256c1a59c5a906"
                    ),
                    ModelFileSpec(
                        relativePath: "joiner.int8.onnx",
                        expectedBytes: 771_805,
                        expectedSHA256: "1d2c6d8e6dabc5eb52de52e95718e9bdfbffbfe7ead3808fb5ffd74e83bd9cae"
                    ),
                    ModelFileSpec(
                        relativePath: "tokens.txt",
                        expectedBytes: 17_086,
                        expectedSHA256: "e4ebb5e72a6aeef47437a55fa2308ebbedb7c51c557de7a89bf965c23ea9af4a"
                    )
                ],
                sourceURL: "https://huggingface.co/ivrit-ai/zipformer2-66m-streaming-he",
                license: "CC-BY-4.0",
                supportedLanguages: [.hebrew],
                quantization: "INT8",
                isVerifiedSource: true,
                folderPath: modelsRoot.appendingPathComponent("zipformer2-he-sherpa-int8").path
            ),
            ModelDescriptor(
                id: "whisper-turbo-q8",
                displayNameHebrew: "Whisper Turbo · compact",
                version: "v3-turbo-q8_0",
                engine: .whisperCpp,
                architecture: "whisper-large-v3-turbo",
                files: [
                    ModelFileSpec(
                        relativePath: "ggml-large-v3-turbo-q8_0.bin",
                        expectedBytes: 874_188_075,
                        expectedSHA256: "317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1"
                    )
                ],
                sourceURL: "https://huggingface.co/ggerganov/whisper.cpp",
                license: "MIT",
                supportedLanguages: [.russian, .english, .mixed, .hebrew],
                quantization: "Q8_0",
                isVerifiedSource: true,
                folderPath: modelsRoot.appendingPathComponent("whisper-turbo-q8").path
            ),
            ModelDescriptor(
                id: "whisper-turbo-f16",
                displayNameHebrew: "Whisper Turbo · full size",
                version: "v3-turbo-f16",
                engine: .whisperCpp,
                architecture: "whisper-large-v3-turbo",
                files: [
                    ModelFileSpec(
                        relativePath: "ggml-large-v3-turbo.bin",
                        expectedBytes: 1_624_555_275,
                        expectedSHA256: "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69"
                    )
                ],
                sourceURL: "https://huggingface.co/ggerganov/whisper.cpp",
                license: "MIT",
                supportedLanguages: [.russian, .english, .mixed, .hebrew],
                quantization: "F16",
                isVerifiedSource: true,
                folderPath: modelsRoot.appendingPathComponent("whisper-turbo-f16").path
            )
        ]
    }

    public func allModels() -> [ModelDescriptor] {
        builtInCatalog() + customDescriptors
    }

    public func descriptor(for id: String) -> ModelDescriptor? {
        allModels().first(where: { $0.id == id })
    }

    /// Reconciles catalog entry with actual files on disk, detecting missing, partial, or corrupted files (§6, B12).
    public func checkHealth(of descriptor: ModelDescriptor, verifyFullSHA256: Bool = false) -> ModelHealthStatus {
        let base = URL(fileURLWithPath: descriptor.folderPath, isDirectory: true)
        var missing: [String] = []

        for spec in descriptor.files {
            let fileURL = base.appendingPathComponent(spec.relativePath)
            let partialURL = base.appendingPathComponent(spec.relativePath + ".partial")
            if FileManager.default.fileExists(atPath: partialURL.path) && !FileManager.default.fileExists(atPath: fileURL.path) {
                return ModelHealthStatus(
                    descriptor: descriptor,
                    isInstalled: false,
                    isHealthy: false,
                    statusMessageHebrew: "Download incomplete"
                )
            }
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                  let fileSize = attrs[.size] as? Int64 else {
                missing.append(spec.relativePath)
                continue
            }
            if let expectedBytes = spec.expectedBytes, fileSize != expectedBytes {
                return ModelHealthStatus(
                    descriptor: descriptor,
                    isInstalled: true,
                    isHealthy: false,
                    statusMessageHebrew: "Damaged or incomplete file"
                )
            }
            if fileSize < 64 {
                return ModelHealthStatus(
                    descriptor: descriptor,
                    isInstalled: true,
                    isHealthy: false,
                    statusMessageHebrew: "Damaged or incomplete file"
                )
            }
            // Fast magic-byte validation for GGML models (`lmgg` / `ggml` / `ggjt` / `GGUF`)
            if descriptor.engine == .whisperCpp && spec.relativePath.hasSuffix(".bin") {
                if !Self.hasValidGGMLMagic(url: fileURL) {
                    return ModelHealthStatus(
                        descriptor: descriptor,
                        isInstalled: true,
                        isHealthy: false,
                        statusMessageHebrew: "Not a Whisper model file"
                    )
                }
            }
            if verifyFullSHA256, let expectedHash = spec.expectedSHA256 {
                if (try? Self.sha256Hex(of: fileURL)) != expectedHash {
                    return ModelHealthStatus(
                        descriptor: descriptor,
                        isInstalled: true,
                        isHealthy: false,
                        statusMessageHebrew: "File check failed"
                    )
                }
            }
        }

        if !missing.isEmpty {
            return ModelHealthStatus(
                descriptor: descriptor,
                isInstalled: false,
                isHealthy: false,
                statusMessageHebrew: "Not installed"
            )
        }

        let badge = descriptor.isVerifiedSource ? "Installed" : "Imported"
        return ModelHealthStatus(descriptor: descriptor, isInstalled: true, isHealthy: true, statusMessageHebrew: badge)
    }

    public func allHealthStatuses() -> [ModelHealthStatus] {
        allModels().map { checkHealth(of: $0, verifyFullSHA256: false) }
    }

    /// Validates and imports a local GGML `.bin` file or Zipformer2 `sherpa-onnx` folder (§6).
    /// Rejects incompatible formats like `.safetensors` or `CTranslate2` (`model.bin` alongside `vocabulary.json`) with clear Hebrew explanations!
    public func importCustomModel(from sourceURL: URL, displayName: String?) async throws -> ModelDescriptor {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDir) else {
            throw ModelRegistryError.missingFiles([sourceURL.lastPathComponent])
        }

        if !isDir.boolValue {
            let ext = sourceURL.pathExtension.lowercased()
            if ext == "safetensors" || ext == "pt" || ext == "pth" {
                throw ModelRegistryError.unsupportedFormat("Raw .\(ext) files are not ready-to-run models. Import a Whisper GGML (.bin) file or a sherpa-onnx folder.")
            }
            if sourceURL.lastPathComponent == "model.bin" {
                let parentVocab = sourceURL.deletingLastPathComponent().appendingPathComponent("vocabulary.json")
                let parentConfig = sourceURL.deletingLastPathComponent().appendingPathComponent("config.json")
                if FileManager.default.fileExists(atPath: parentVocab.path) || FileManager.default.fileExists(atPath: parentConfig.path) {
                    if !Self.hasValidGGMLMagic(url: sourceURL) {
                        throw ModelRegistryError.unsupportedFormat("This is a CTranslate2 (faster-whisper) model, which is not supported by whisper.cpp. Choose a GGML file instead.")
                    }
                }
            }
            guard ext == "bin", Self.hasValidGGMLMagic(url: sourceURL) else {
                throw ModelRegistryError.unsupportedFormat("Not a valid whisper.cpp GGML file (magic header check failed).")
            }

            let attrs = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
            let size = (attrs[.size] as? Int64) ?? 0
            try ensureFreeSpace(requiredBytes: size + 64 * 1024 * 1024)

            let customID = "custom-whisper-\(UUID().uuidString.prefix(8).lowercased())"
            let destDir = modelsRoot.appendingPathComponent(customID, isDirectory: true)
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let destFile = destDir.appendingPathComponent(sourceURL.lastPathComponent)
            let hash: String
            do {
                try FileManager.default.copyItem(at: sourceURL, to: destFile)
                hash = try Self.sha256Hex(of: destFile)
            } catch {
                try? FileManager.default.removeItem(at: destDir)
                throw error
            }

            let descriptor = ModelDescriptor(
                id: customID,
                displayNameHebrew: displayName ?? "Imported Whisper (\(sourceURL.lastPathComponent))",
                version: "custom",
                engine: .whisperCpp,
                architecture: "whisper-ggml",
                files: [ModelFileSpec(relativePath: sourceURL.lastPathComponent, expectedBytes: size, expectedSHA256: hash)],
                sourceURL: sourceURL.path,
                license: "Local Import",
                supportedLanguages: DictationLanguageMode.allCases,
                quantization: "Custom",
                isVerifiedSource: false,
                folderPath: destDir.path
            )

            // Smoke-test loading the model before accepting it into the catalog (§6)!
            let probe = WhisperRollingAdapter()
            do {
                _ = try await probe.validate(descriptor)
                try await probe.load(descriptor)
                try await probe.warmUp()
                await probe.unload()
            } catch {
                try? FileManager.default.removeItem(at: destDir)
                throw ModelRegistryError.loadValidationFailed(error.localizedDescription)
            }

            customDescriptors.append(descriptor)
            saveCustomCatalog()
            return descriptor
        } else {
            // Check if folder is a CTranslate2 directory vs sherpa-onnx transducer directory
            let ct2Config = sourceURL.appendingPathComponent("config.json")
            let ct2Model = sourceURL.appendingPathComponent("model.bin")
            if FileManager.default.fileExists(atPath: ct2Config.path) && FileManager.default.fileExists(atPath: ct2Model.path) {
                throw ModelRegistryError.unsupportedFormat("This folder is a CTranslate2 (faster-whisper) model. Provide a Whisper GGML .bin file or a sherpa-onnx folder.")
            }

            let contents = (try? FileManager.default.contentsOfDirectory(atPath: sourceURL.path)) ?? []
            guard let enc = contents.first(where: { $0.contains("encoder") && $0.hasSuffix(".onnx") }),
                  let dec = contents.first(where: { $0.contains("decoder") && $0.hasSuffix(".onnx") }),
                  let join = contents.first(where: { $0.contains("joiner") && $0.hasSuffix(".onnx") }),
                  contents.contains("tokens.txt") else {
                throw ModelRegistryError.unsupportedFormat("Incomplete sherpa-onnx folder (requires encoder, decoder, joiner, and tokens.txt).")
            }

            let customID = "custom-sherpa-\(UUID().uuidString.prefix(8).lowercased())"
            let destDir = modelsRoot.appendingPathComponent(customID, isDirectory: true)
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

            var specs: [ModelFileSpec] = []
            for f in [enc, dec, join, "tokens.txt"] {
                let s = sourceURL.appendingPathComponent(f)
                let d = destDir.appendingPathComponent(f)
                do { try FileManager.default.copyItem(at: s, to: d) } catch {
                    try? FileManager.default.removeItem(at: destDir)
                    throw error
                }
                let sz = (try? FileManager.default.attributesOfItem(atPath: d.path)[.size] as? Int64) ?? nil
                let sha = try? Self.sha256Hex(of: d)
                specs.append(ModelFileSpec(relativePath: f, expectedBytes: sz, expectedSHA256: sha))
            }

            let descriptor = ModelDescriptor(
                id: customID,
                displayNameHebrew: displayName ?? "Imported Streaming (\(sourceURL.lastPathComponent))",
                version: "custom",
                engine: .sherpaOnnxZipformer2,
                architecture: "zipformer2-transducer",
                files: specs,
                sourceURL: sourceURL.path,
                license: "Local Import",
                supportedLanguages: [.hebrew],
                quantization: "ONNX",
                isVerifiedSource: false,
                folderPath: destDir.path
            )

            let probe = SherpaStreamingAdapter()
            do {
                _ = try await probe.validate(descriptor)
                try await probe.load(descriptor)
                try await probe.warmUp()
                await probe.unload()
            } catch {
                try? FileManager.default.removeItem(at: destDir)
                throw ModelRegistryError.loadValidationFailed(error.localizedDescription)
            }

            customDescriptors.append(descriptor)
            saveCustomCatalog()
            return descriptor
        }
    }

    public func deleteCustomModel(id: String) throws {
        guard let idx = customDescriptors.firstIndex(where: { $0.id == id }) else { return }
        let desc = customDescriptors.remove(at: idx)
        try? FileManager.default.removeItem(atPath: desc.folderPath)
        saveCustomCatalog()
    }

    // MARK: - Helpers

    public static func hasValidGGMLMagic(url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4), head.count == 4 else { return false }
        let magicLE = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        // Standard ggml / ggmf / ggjt / GGUF magic constants
        let validMagics: Set<UInt32> = [
            0x67676d6c, // "ggml"
            0x6c6d6767, // "lmgg" (little-endian ggml)
            0x67676d66, // "ggmf"
            0x666d6767,
            0x67676a74, // "ggjt"
            0x746a6767,
            0x46554747, // "GGUF"
            0x47475546
        ]
        return validMagics.contains(magicLE)
    }

    public static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            if let chunk = try? handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                hasher.update(data: chunk)
                return true
            }
            return false
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func ensureFreeSpace(requiredBytes: Int64) throws {
        let values = try modelsRoot.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let avail = values.volumeAvailableCapacityForImportantUsage, avail < requiredBytes {
            throw ModelRegistryError.insufficientDiskSpace
        }
    }

    private func saveCustomCatalog() {
        if let data = try? JSONEncoder().encode(customDescriptors) {
            try? data.write(to: customCatalogURL, options: .atomic)
        }
    }
}

/// Manages warm loaded ASRAdapter instances, active session leases, safe model hot-swapping between dictations,
/// and automatic eviction of idle secondary models under macOS memory pressure (§5, §6, §7.1, B13).
public actor ModelPool: ModelLeaseManaging {
    private struct Entry {
        let descriptor: ModelDescriptor
        let adapter: ASRAdapter
        var activeLeases: Int
        var lastUsedDate: Date
    }

    private let registry: ModelRegistry
    private let adapterFactory: @Sendable (EngineFamily) -> ASRAdapter
    private var entries: [String: Entry] = [:]
    private struct PendingLoad {
        let task: Task<Entry, Error>
        var leases = 1
    }
    private var loading: [String: PendingLoad] = [:]
    private var warming: [String: Task<Void, Error>] = [:]
    private let maxCachedModels: Int
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private let secondaryIdleSeconds: Double?
    private var primaryModelID: String?
    private var unloadsPrimary = false
    private var idleTimers: [String: Task<Void, Never>] = [:]

    public init(
        registry: ModelRegistry,
        maxCachedModels: Int = 2,
        secondaryIdleSeconds: Double? = nil,
        adapterFactory: (@Sendable (EngineFamily) -> ASRAdapter)? = nil
    ) {
        self.registry = registry
        self.maxCachedModels = max(1, maxCachedModels)
        self.secondaryIdleSeconds = secondaryIdleSeconds
        self.adapterFactory = adapterFactory ?? { family in
            switch family {
            case .whisperCpp:
                return WhisperRollingAdapter()
            case .sherpaOnnxZipformer2:
                return SherpaStreamingAdapter()
            case .mock:
                return MockASRAdapter()
            }
        }
    }

    public func installMemoryPressureMonitor() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in
            Task { await self?.evictIdleModelsOnMemoryPressure() }
        }
        source.resume()
        memoryPressureSource = source
    }

    /// The primary model stays loaded unless `unloadWhenIdle` is on. Any other model is unloaded after it
    /// has been idle for `secondaryIdleSeconds`, so one Mix dictation does not hold its memory all day.
    public func setPrimaryModel(_ modelID: String, unloadWhenIdle: Bool = false) {
        primaryModelID = modelID
        unloadsPrimary = unloadWhenIdle
        idleTimers.removeValue(forKey: modelID)?.cancel()
        for (id, entry) in entries where entry.activeLeases == 0 { scheduleIdleUnload(id) }
    }

    private func scheduleIdleUnload(_ modelID: String) {
        guard let seconds = secondaryIdleSeconds, let primaryModelID, unloadsPrimary || modelID != primaryModelID else { return }
        idleTimers[modelID]?.cancel()
        idleTimers[modelID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.unloadIfStillIdle(modelID)
        }
    }

    private func unloadIfStillIdle(_ modelID: String) async {
        // Cancellation can arrive after the sleep ended, so check the live state again.
        guard !Task.isCancelled, unloadsPrimary || modelID != primaryModelID, entries[modelID]?.activeLeases == 0,
              let entry = entries.removeValue(forKey: modelID) else { return }
        idleTimers[modelID] = nil
        await entry.adapter.unload()
    }

    /// Preloads and warms up the configured primary model in the background using a non-private synthetic tone (§7.1).
    public func preloadAndWarmUp(modelID: String) async throws {
        if let pending = warming[modelID] { return try await pending.value }
        let task = Task { try await self.warmOnce(modelID: modelID) }
        warming[modelID] = task
        defer { warming[modelID] = nil }
        try await task.value
    }

    private func warmOnce(modelID: String) async throws {
        let (adapter, _, wasWarm) = try await acquireAdapter(modelID: modelID)
        do {
            if !wasWarm { try await adapter.warmUp() }
        } catch {
            await releaseLease(modelID: modelID)
            throw error
        }
        await releaseLease(modelID: modelID)
    }

    public func acquireAdapter(modelID: String) async throws -> (adapter: ASRAdapter, descriptor: ModelDescriptor, wasWarm: Bool) {
        idleTimers.removeValue(forKey: modelID)?.cancel()
        if var existing = entries[modelID] {
            existing.activeLeases += 1
            existing.lastUsedDate = Date()
            entries[modelID] = existing
            let warm = await existing.adapter.isWarm
            return (existing.adapter, existing.descriptor, warm)
        }

        // Register every waiting lease before suspension. An early caller can release
        // immediately, even before the other callers have resumed on this actor.
        let task: Task<Entry, Error>
        if let pending = loading[modelID] {
            loading[modelID]?.leases += 1
            task = pending.task
        } else {
            task = Task { try await self.loadOnce(modelID: modelID) }
            loading[modelID] = PendingLoad(task: task)
        }
        let entry = try await task.value
        return (entry.adapter, entry.descriptor, false)
    }

    public func acquireIfLoaded(modelID: String) async -> ASRAdapter? {
        guard var entry = entries[modelID] else { return nil }
        idleTimers.removeValue(forKey: modelID)?.cancel()
        entry.activeLeases += 1
        entry.lastUsedDate = Date()
        entries[modelID] = entry
        return entry.adapter
    }

    private func loadOnce(modelID: String) async throws -> Entry {
        defer { loading[modelID] = nil }
        guard let descriptor = await registry.descriptor(for: modelID) else {
            throw ModelRegistryError.modelNotFound(modelID)
        }

        let health = await registry.checkHealth(of: descriptor, verifyFullSHA256: false)
        guard health.isHealthy else {
            throw ModelRegistryError.corruptedFile(health.statusMessageHebrew)
        }

        // Evict oldest idle model if cache exceeds maxCachedModels
        await evictLeastRecentlyUsedIdleIfNeeded(keepingBelow: maxCachedModels)

        let adapter = adapterFactory(descriptor.engine)
        _ = try await adapter.validate(descriptor)
        try await adapter.load(descriptor)

        let entry = Entry(descriptor: descriptor, adapter: adapter,
                          activeLeases: loading[modelID]?.leases ?? 1, lastUsedDate: Date())
        entries[modelID] = entry
        return entry
    }

    public func releaseLease(modelID: String) async {
        guard var existing = entries[modelID] else { return }
        existing.activeLeases = max(0, existing.activeLeases - 1)
        existing.lastUsedDate = Date()
        entries[modelID] = existing
        if existing.activeLeases == 0 { scheduleIdleUnload(modelID) }
        if entries.count > maxCachedModels {
            await evictLeastRecentlyUsedIdleIfNeeded(keepingBelow: maxCachedModels + 1)
        }
    }

    /// Evicts all models with `activeLeases == 0` under memory pressure while strictly protecting any active dictation (B13!).
    public func evictIdleModelsOnMemoryPressure() async {
        let idleIDs = entries.filter { $0.value.activeLeases == 0 }.map(\.key)
        for id in idleIDs {
            // An earlier unload may have suspended the actor while a lease was acquired.
            if entries[id]?.activeLeases == 0, let entry = entries.removeValue(forKey: id) {
                await entry.adapter.unload()
            }
        }
    }

    public func loadedModelIDs() -> [String] {
        Array(entries.keys)
    }

    public func unloadAllIdle() async {
        await evictIdleModelsOnMemoryPressure()
    }

    private func evictLeastRecentlyUsedIdleIfNeeded(keepingBelow limit: Int) async {
        while entries.count >= limit {
            let idleCandidates = entries.values.filter { $0.activeLeases == 0 }
                .sorted { $0.lastUsedDate < $1.lastUsedDate }
            guard let victim = idleCandidates.first else { break }
            entries.removeValue(forKey: victim.descriptor.id)
            await victim.adapter.unload()
        }
    }
}
