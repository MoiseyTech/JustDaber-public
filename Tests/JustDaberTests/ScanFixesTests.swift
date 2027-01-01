import AppKit
import Foundation
import JustDaberCore
@testable import JustDaberDelivery
@testable import JustDaberEngines
import Testing

/// Round 12: weak spots found while reading every file again.
struct ScanFixesTests {
    /// Clipboard managers skip a copy that carries this type (nspasteboard.org). Dictated text only passes through.
    @MainActor @Test func dictatedTextIsMarkedAsPassingThroughTheClipboard() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        MacTextInsertionService.writeTransient("שלום", to: board)
        #expect(board.string(forType: .string) == "שלום")
        #expect(board.types?.contains(NSPasteboard.PasteboardType("org.nspasteboard.TransientType")) == true)
        #expect(board.types?.contains(MacTextInsertionService.transientPasteboardType) == true)
    }

    @Test func aFailedModelImportLeavesNothingBehind() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ImportTest-\(UUID().uuidString)")
        let source = root.appendingPathComponent("source"), models = root.appendingPathComponent("models")
        for folder in [source, models] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["encoder.onnx", "decoder.onnx", "joiner.onnx", "tokens.txt"] {
            try Data(repeating: 1, count: 128).write(to: source.appendingPathComponent(name))
        }
        let locked = source.appendingPathComponent("tokens.txt").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
        let registry = ModelRegistry(modelsRoot: models)
        await #expect(throws: (any Error).self) { try await registry.importCustomModel(from: source, displayName: nil) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: models.path).filter { $0.hasPrefix("custom-") } == [])
    }

    @Test func aFileThatCannotBeReadDoesNotPassTheFullCheck() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HealthTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("tokens.txt")
        try Data(repeating: 1, count: 128).write(to: file)
        let model = ModelDescriptor(id: "x", displayNameHebrew: "x", version: "1", engine: .sherpaOnnxZipformer2, architecture: "x",
            files: [ModelFileSpec(relativePath: "tokens.txt", expectedBytes: 128, expectedSHA256: String(repeating: "0", count: 64))],
            sourceURL: "", license: "", supportedLanguages: [.hebrew], quantization: "", isVerifiedSource: false, folderPath: root.path)
        let registry = ModelRegistry(modelsRoot: root)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        #expect(await registry.checkHealth(of: model, verifyFullSHA256: true).isHealthy == false)
    }

    /// The helper can stop before it reads the prompt. Writing to it then must give an error, not end JustDaber.
    @Test(.timeLimit(.minutes(1))) func aHelperThatStopsEarlyGivesAnError() async throws {
        let helper = FileManager.default.temporaryDirectory.appendingPathComponent("helper-\(UUID().uuidString).sh")
        try Data("#!/bin/sh\nexec 0<&-\necho '{\"ok\":false,\"error\":\"stopped early\"}'\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        defer { try? FileManager.default.removeItem(at: helper) }
        await #expect(throws: AIPolishError.self) {
            try await LocalAIPolishService().runIsolatedHelper(helperURL: helper, modelURL: helper,
                prompt: String(repeating: "א", count: 1_000_000), maxTokens: 8, runID: UUID())
        }
    }
}
