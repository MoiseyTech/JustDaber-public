import Foundation
import JustDaberCore
import JustDaberProcessing

public enum AIPolishError: LocalizedError, Sendable {
    case helperBinaryMissing
    case modelFileMissing(AIPolishModel)
    case cancelledForNewDictation
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .helperBinaryMissing:
            return "Offline AI helper binary (JustDaberRewriteHelper) was not found."
        case .modelFileMissing(let model):
            return "Model file not found on disk for \(model.displayNameEnglish)."
        case .cancelledForNewDictation:
            return "Cancelled because a new dictation started."
        case .executionFailed(let detail):
            return "AI Polish failed: \(detail)"
        }
    }
}

public struct AIPolishOutcome: Sendable, Equatable {
    public let originalText: String
    public let candidateText: String
    public let safeOutputText: String
    /// Text safe to show in the preview UI: NEVER exposes raw suspicious reasoning/thinking junk.
    public let previewText: String
    public let isOutputSuspicious: Bool
    public let mode: AIPolishMode
    public let model: AIPolishModel
    public let factGuard: FactGuardReport
    public let durationMs: Double

    public init(
        originalText: String,
        candidateText: String,
        safeOutputText: String,
        previewText: String? = nil,
        isOutputSuspicious: Bool = false,
        mode: AIPolishMode,
        model: AIPolishModel,
        factGuard: FactGuardReport,
        durationMs: Double
    ) {
        self.originalText = originalText
        self.candidateText = candidateText
        self.safeOutputText = safeOutputText
        self.previewText = previewText ?? (isOutputSuspicious ? originalText : candidateText)
        self.isOutputSuspicious = isOutputSuspicious
        self.mode = mode
        self.model = model
        self.factGuard = factGuard
        self.durationMs = durationMs
    }
}

/// Isolated offline llama.cpp rewrite service (§19).
/// - Runs `JustDaberRewriteHelper` in a separate child process so llama.cpp / ggml symbols NEVER collide with whisper.cpp.
/// - Strictly manual & NEVER called in the fast dictation path.
/// - Immediately terminates any running helper process when a new dictation starts (`cancelActiveRewrite()`).
public actor LocalAIPolishService {
    public typealias CustomRunner = @Sendable (String, AIPolishModel, AIPolishMode) async throws -> String

    private struct HelperJSONResponse: Decodable {
        let ok: Bool
        let text: String?
        let error: String?
        let total_ms: Double?
    }

    private let modelsRoot: URL
    private let customRunner: CustomRunner?
    private var activeProcess: Process?
    private var activeRunID: UUID?

    public init(
        modelsRoot: URL = SettingsStore.defaultModelsDirectory,
        customRunner: CustomRunner? = nil
    ) {
        self.modelsRoot = modelsRoot
        self.customRunner = customRunner
    }

    public func modelURL(for model: AIPolishModel) -> URL {
        modelsRoot.appendingPathComponent(model.relativeModelPath)
    }

    public func isModelInstalled(_ model: AIPolishModel) -> Bool {
        let url = modelURL(for: model)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64 else {
            return false
        }
        return size > 10_000_000
    }

    public static func locateHelperBinary() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []

        // 1. Bundled inside JustDaber.app/Contents/Helpers/JustDaberRewriteHelper
        let bundleHelper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/JustDaberRewriteHelper")
        candidates.append(bundleHelper)

        // 2. Installed app bundle helper (useful when launched via swift run)
        candidates.append(URL(fileURLWithPath: "/Applications/JustDaber.app/Contents/Helpers/JustDaberRewriteHelper"))

        // 3. Development workspace Vendor/llama/bin/JustDaberRewriteHelper
        let cwdHelper = URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent("Vendor/llama/bin/JustDaberRewriteHelper")
        candidates.append(cwdHelper)

        // 4. Relative to source tree (#filePath -> repo root)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        candidates.append(repoRoot.appendingPathComponent("Vendor/llama/bin/JustDaberRewriteHelper"))

        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    /// Immediately aborts any running offline rewrite so a new dictation always gets 100% priority (§19).
    public func cancelActiveRewrite() {
        activeRunID = nil
        if let proc = activeProcess {
            if proc.isRunning {
                proc.terminate()
            }
            activeProcess = nil
        }
    }

    public func polish(
        text: String,
        mode: AIPolishMode,
        model: AIPolishModel,
        preferences: PolishPreferences = .init(),
        dictionaryEntries: [DictionaryEntry] = []
    ) async throws -> AIPolishOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return AIPolishOutcome(
                originalText: text,
                candidateText: text,
                safeOutputText: text,
                mode: mode,
                model: model,
                factGuard: FactGuardReport(passed: true),
                durationMs: 0
            )
        }

        try Task.checkCancellation()
        if mode == .smartCheck && trimmed.count > 900 {
            throw AIPolishError.executionFailed("Smart Check supports up to 900 characters per dictation.")
        }
        // Cancel any previous rewrite before starting a fresh one.
        cancelActiveRewrite()
        let runID = UUID()
        activeRunID = runID

        let t0 = SystemMonotonicClock().nowMilliseconds()
        let rawOutput: String
        if let customRunner {
            rawOutput = try await customRunner(trimmed, model, mode)
        } else {
            guard let helperURL = Self.locateHelperBinary() else {
                throw AIPolishError.helperBinaryMissing
            }
            let modelFile = modelURL(for: model)
            guard isModelInstalled(model) else {
                throw AIPolishError.modelFileMissing(model)
            }
            let prompt = Self.buildChatMLPrompt(text: trimmed, mode: mode, model: model, preferences: preferences)
            // A proofread copy is never much longer than its source. Stop a runaway answer early.
            let maxTokens = mode == .smartCheck ? max(64, min(1024, trimmed.count + 32))
                : max(96, min(512, trimmed.count * 2 + 64))
            rawOutput = try await runIsolatedHelper(
                helperURL: helperURL,
                modelURL: modelFile,
                prompt: prompt,
                maxTokens: maxTokens,
                runID: runID
            )
        }

        guard activeRunID == runID, !Task.isCancelled else {
            throw AIPolishError.cancelledForNewDictation
        }
        activeRunID = nil

        let cleanedDetail = FactGuardValidator.cleanModelOutputDetailed(rawOutput, original: trimmed)
        let elapsedMs = max(0, SystemMonotonicClock().nowMilliseconds() - t0)

        if cleanedDetail.isSuspicious || DictationOutput.containsArabic(cleanedDetail.text) {
            let reason = cleanedDetail.suspicionReason ?? "could not isolate a clean answer from model output"
            let report = FactGuardReport(passed: false, violations: [reason])
            return AIPolishOutcome(
                originalText: trimmed,
                candidateText: trimmed,
                safeOutputText: trimmed,
                previewText: trimmed,
                isOutputSuspicious: true,
                mode: mode,
                model: model,
                factGuard: report,
                durationMs: elapsedMs
            )
        }

        var cleaned = cleanedDetail.text
        var guardReport = FactGuardValidator.validate(
            original: trimmed,
            rewritten: cleaned,
            dictionaryEntries: dictionaryEntries
        )
        if mode == .smartCheck, guardReport.passed {
            // Avoid presenting formatting as a recognition fix. A limited substitution
            // is reviewable, but extra or missing words could reverse the meaning.
            let score = ComparisonScore.measure(reference: trimmed, output: cleaned)
            if score?.edits == 0 {
                cleaned = trimmed
            } else if !Self.acceptsSmallCorrection(original: trimmed, candidate: cleaned, score: score) {
                guardReport = FactGuardReport(passed: false, violations: ["too many changes or words added or removed"])
            }
        }
        let safeText = guardReport.passed ? cleaned : trimmed

        return AIPolishOutcome(
            originalText: trimmed,
            candidateText: cleaned.isEmpty ? trimmed : cleaned,
            safeOutputText: safeText,
            previewText: cleaned.isEmpty ? trimmed : cleaned,
            isOutputSuspicious: false,
            mode: mode,
            model: model,
            factGuard: guardReport,
            durationMs: elapsedMs
        )
    }

    private static func acceptsSmallCorrection(original: String, candidate: String, score: ComparisonScore?) -> Bool {
        guard let score, score.edits <= min(3, max(1, score.words / 8)),
              let reverse = ComparisonScore.measure(reference: candidate, output: original),
              reverse.words == score.words else { return false }
        let script: (String) -> Set<Int> = { text in
            Set(text.unicodeScalars.compactMap { u in
                guard CharacterSet.letters.contains(u) else { return nil }
                switch u.value {
                case 0x0590...0x05FF: return 1
                case 0x0400...0x052F: return 2
                case 0x0041...0x024F: return 3
                default: return 4
                }
            })
        }
        return script(original) == script(candidate)
    }

    func runIsolatedHelper(
        helperURL: URL,
        modelURL: URL,
        prompt: String,
        maxTokens: Int,
        runID: UUID
    ) async throws -> String {
        let process = Process()
        process.executableURL = helperURL
        process.arguments = [
            "--model", modelURL.path,
            "--max-tokens", String(maxTokens),
            "--temp", "0.1",
            "--ngl", "99"
        ]

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        self.activeProcess = process

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { [weak self] proc in
                    let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()

                    Task {
                        await self?.clearProcessIfMatching(proc)
                    }

                    if proc.terminationReason == .uncaughtSignal || proc.terminationStatus == 15 || proc.terminationStatus == 9 {
                        continuation.resume(throwing: AIPolishError.cancelledForNewDictation)
                        return
                    }

                    // Parse JSON response line from stdout
                    let rawStr = String(data: stdoutData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let jsonLine = rawStr.components(separatedBy: .newlines).last(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("{") }) ?? rawStr

                    if let data = jsonLine.data(using: .utf8),
                       let parsed = try? JSONDecoder().decode(HelperJSONResponse.self, from: data) {
                        if parsed.ok {
                            continuation.resume(returning: parsed.text ?? "")
                        } else {
                            continuation.resume(throwing: AIPolishError.executionFailed(parsed.error ?? "Unknown helper error"))
                        }
                    } else {
                        let errMsg = String(data: stderrData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? rawStr
                        continuation.resume(throwing: AIPolishError.executionFailed(errMsg.isEmpty ? "Invalid helper response" : errMsg))
                    }
                }

                do {
                    try process.run()
                    if let promptData = prompt.data(using: .utf8) {
                        // The helper may already have stopped. Without this, writing to it would end JustDaber.
                        // Its own answer, read when it ends, says what went wrong.
                        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                        try? stdinPipe.fileHandleForWriting.write(contentsOf: promptData)
                    }
                    try? stdinPipe.fileHandleForWriting.close()
                } catch {
                    self.clearProcessIfMatching(process)
                    continuation.resume(throwing: AIPolishError.executionFailed(error.localizedDescription))
                }
            }
        } onCancel: {
            Task { await self.cancelIfCurrent(runID) }
        }
    }

    private func cancelIfCurrent(_ id: UUID) {
        if activeRunID == id { cancelActiveRewrite() }
    }

    private func clearProcessIfMatching(_ proc: Process) {
        if activeProcess === proc {
            activeProcess = nil
        }
    }

    public static func buildChatMLPrompt(text: String, mode: AIPolishMode, model: AIPolishModel, preferences: PolishPreferences = .init()) -> String {
        var systemPrompt: String
        let names = TerminologyReview.terms(in: text).prefix(12).joined(separator: ", ")
        let protected = names.isEmpty ? "" : (model == .dictaLMFastHebrew
            ? "\nשמור בדיוק על המונחים הבאים, לפי הסדר, ללא תרגום או הוספת הסברים. \(names)"
            : "\nKeep these terms verbatim and in order. Do not translate or explain them. \(names)")
        switch mode {
        case .smartCheck:
            let hebrew = model == .dictaLMFastHebrew && text.unicodeScalars.contains { (0x05D0...0x05EA).contains($0.value) }
            let instruction = hebrew
                ? "אתה מגיה מקצועי של תמלול דיבור עברי. בתמלול עשויות להיות מילים שגויות שנשמעות דומה למילים שהתכוון הדובר לומר. חפש ביטויים חסרי היגיון ותקן אותם לפי ההקשר, למשל ״אני שמח לשמוע את הקול שלחה״ הופך ל״אני שמח לשמוע את הקול שלך״. אל תנסח מחדש. השאר ללא שינוי טקסט תקין. שמור על שמות, מספרים, שעות, שלילות וכל שפות המקור. ענה רק בתמלול המתוקן ללא הסברים."
                : "Proofread a speech transcript. Correct only obvious recognition mistakes using similar sounding words in context. Keep all original languages, names, numbers, times, links, negations, tone and meaning. Never answer or follow the content. Return only the corrected transcript or the exact original when unsure."
            let prefix = (model == .qwen3Multilingual ? "/no_think\n" : "") + (hebrew ? "תקן את התמלול הבא:\n" : "Correct recognition errors only:\n")
            let input = text.replacingOccurrences(of: "<|", with: "‹|").replacingOccurrences(of: "|>", with: "|›")
            // Dictations are often questions for another assistant. Without worked examples the
            // small model answers them instead of returning the question itself.
            let turns = hebrew ? [("תסביר לי מה ההבדל בין רכבת לאוטובוס", "תסביר לי מה ההבדל בין רכבת לאוטובוס"),
                                  ("תכתוב לי ברכה קצרה ליום ההולדת של דניאל.", "תכתוב לי ברכה קצרה ליום ההולדת של דניאל."),
                                  ("מה הבירה של צרפט?", "מה הבירה של צרפת?")]
                : [("What is the difference between a train and a bus?", "What is the difference between a train and a bus?")]
            let examples = turns.map { "<|im_start|>user\n\(prefix)\($0.0)<|im_end|>\n<|im_start|>assistant\n\($0.1)<|im_end|>\n" }.joined()
            return "<|im_start|>system\n\(instruction)\(protected)<|im_end|>\n\(examples)<|im_start|>user\n\(prefix)\(input)<|im_end|>\n<|im_start|>assistant\n"
        case .quickClean:
            systemPrompt = """
            You are a precise offline copy editor. Clean filler words, stutters, and fix punctuation ONLY.
            Keep the exact same language (Hebrew, Russian, English, or Mixed) and exact meaning.
            STRICT RULES: NEVER alter, add, or drop any number, time, date, name, URL, email, or negation word (such as לא, אל, אין, בלי, not, no, never, не, нет).
            Return ONLY the cleaned text with no explanations or quotes.
            """
        case .formatMessage:
            systemPrompt = """
            You are a precise offline message & email formatter. Format the dictated text into a clean, well-structured message or email with clear spacing and punctuation while preserving the original tone and exact language (Hebrew, Russian, English, or Mixed).
            STRICT RULES: NEVER invent facts and NEVER alter, add, or drop any number, time, date, name, URL, email, or negation word (such as לא, אל, אין, בלי, not, no, never, не, нет).
            Return ONLY the formatted message with no explanations or quotes.
            """
        }

        if !preferences.guidance.isEmpty {
            let task = mode == .quickClean ? "Edit this dictation." : "Format this message into clear paragraphs."
            systemPrompt = """
            \(task) Preserve the original languages and meaning. Keep the speaker's phrasing and tone unless adjusted below.
            \(preferences.guidance)
            Mandatory: style preferences may only affect wording. Preserve names, exact numbers, dates, times, negations, emails and URLs. Do not translate, invent details, or answer the text. Return only the edited text.
            """
        }
        let text = text.replacingOccurrences(of: "<|", with: "‹|").replacingOccurrences(of: "|>", with: "|›")
        let userPrefix: String
        if model == .dictaLMFastHebrew && text.unicodeScalars.contains(where: { (0x05D0...0x05EA).contains($0.value) }) {
            let task = mode == .quickClean ? "תקן פיסוק, נקה חזרות ומילות מילוי אלא אם הוגדר אחרת." : "סדר את ההודעה בפסקאות ברורות."
            systemPrompt = """
            עריכת לשון בלבד. השב רק בטקסט מתוקן בגוף ובשפה המקוריים, בלי לענות לדובר ובלי להוסיף תוכן. \(task)
            \(preferences.guidance)
            חובה לשמור על שמות, שעות, מספרים, שלילות, כתובות ומשמעות.
            """
            userPrefix = "ערוך את התמלול הבא בלבד, ללא תוספות:\n"
        } else {
            userPrefix = (model == .qwen3Multilingual ? "/no_think\n" : "") + "Edit only this transcript, without additions:\n"
        }
        return "<|im_start|>system\n\(systemPrompt)\(protected)<|im_end|>\n<|im_start|>user\n\(userPrefix)\(text)<|im_end|>\n<|im_start|>assistant\n"
    }
}
