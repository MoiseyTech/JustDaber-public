import Foundation
@testable import JustDaberEngines

/// The pool checks a model's size and header before it loads it. These tests load a mock instead, so empty files with
/// the right size and header are enough, and the real models do not have to be installed.
enum StandInModels {
    static let registry: ModelRegistry = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("JustDaberStandInModels-\(UUID().uuidString)")
        // The files are sparse: full size, almost no space on disk.
        for (path, bytes) in [("ivrit-turbo-f16/ggml-model.bin", 1_624_555_275),
                              ("whisper-turbo-q8/ggml-large-v3-turbo-q8_0.bin", 874_188_075)] {
            let file = root.appendingPathComponent(path)
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: file.path, contents: Data("lmgg".utf8))
            if let handle = try? FileHandle(forWritingTo: file) {
                try? handle.truncate(atOffset: UInt64(bytes))
                try? handle.close()
            }
        }
        return ModelRegistry(modelsRoot: root)
    }()
}
