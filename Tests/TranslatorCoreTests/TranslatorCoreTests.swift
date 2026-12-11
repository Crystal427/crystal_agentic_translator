import Foundation
import Network
import XCTest
@testable import TranslatorCore

private extension TranslationPipeline {
    func createOutlineJob(name: String, sources: [SourceDocument], series: Bool, settings: AppSettings) async throws -> TranslationJob {
        var settings = settings
        settings.translationWorkflow = .outline
        return try await createJob(name: name, sources: sources, series: series, settings: settings)
    }
}

final class TextProcessingTests: XCTestCase {
    func testNormalizeLineEndingsTrailingWhitespaceAndBlankRuns() {
        let input = "First  \r\n\r\n\r\n\r\n\r\nSecond\t \r"
        XCTAssertEqual(TextProcessor.normalize(input), "First\n\n\n\nSecond\n")
    }

    func testDecodeHonorsUTF8AndUTF16BOMs() throws {
        let utf8 = Data([0xEF, 0xBB, 0xBF]) + Data("日本語".utf8)
        let utf16 = Data([0xFF, 0xFE]) + "中文".data(using: .utf16LittleEndian)!
        XCTAssertEqual(try TextProcessor.decode(utf8), "日本語")
        XCTAssertEqual(try TextProcessor.decode(utf16), "中文")
    }

    func testDecodeSupportsGBKAndShiftJIS() throws {
        let gbk = String.Encoding(rawValue: 0x80000631)
        XCTAssertEqual(try TextProcessor.decode("中文测试".data(using: gbk)!), "中文测试")
        XCTAssertEqual(try TextProcessor.decode("日本語です".data(using: .shiftJIS)!), "日本語です")
    }

    func testFallbackSubchunkReassemblyPreservesWhitespace() {
        let source = String(repeating: "甲", count: 1_300) + " \n\n " + String(repeating: "乙", count: 1_300)
        let whole = TextChunker.makeChunks(fileIndex: 0, fileName: "story.txt", text: source, maxCharacters: 10_000, contextCharacters: 0)[0]
        let parts = TextChunker.makeChunks(fileIndex: 0, fileName: whole.fileName, text: whole.source, maxCharacters: 2_500, contextCharacters: 0)
        XCTAssertGreaterThan(parts.count, 1)
        XCTAssertEqual(parts.map(\.rawText).joined(), whole.source)
        let translations = parts.indices.map { " 译文\($0) \n" }
        let expected = zip(parts, translations).map { part, translation in
            part.leadingWhitespace + translation.trimmingCharacters(in: .whitespacesAndNewlines) + part.trailingWhitespace
        }.joined()
        XCTAssertEqual(TranslationPipeline.reassembleFallbackTranslations(parts: parts, translations: translations), expected)
        XCTAssertTrue(expected.contains("\n\n "))
    }

    func testChunkingIsLosslessAndRespectsConfiguredMaximum() {
        let source = (0..<80).map { "第\($0 + 1)章\n\(String(repeating: "故事。", count: 90))\n\n" }.joined()
        let chunks = TextChunker.makeChunks(fileIndex: 0, fileName: "book.txt", text: source, maxCharacters: 900, contextCharacters: 40)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertEqual(chunks.map(\.rawText).joined(), source)
        XCTAssertTrue(chunks.allSatisfy { $0.rawText.count <= 900 })
        XCTAssertTrue(chunks[0].previousTail.isEmpty)
        XCTAssertFalse(chunks[1].previousTail.isEmpty)
        XCTAssertFalse(chunks[0].nextHead.isEmpty)
    }

    func testChunkingLongUnbrokenLineKeepsAllCharacters() {
        let source = String(repeating: "abc。", count: 700)
        let chunks = TextChunker.makeChunks(fileIndex: 0, fileName: "line.txt", text: source, maxCharacters: 400, contextCharacters: 20)
        XCTAssertEqual(chunks.map(\.rawText).joined(), source)
        XCTAssertTrue(chunks.allSatisfy { $0.rawText.count <= 400 })
    }

    func testTrailingWhitespaceTailDoesNotCreateEmptyOrOversizedChunk() {
        let source = String(repeating: "a", count: 1_000) + "\n"
        let chunks = TextChunker.makeChunks(fileIndex: 0, fileName: "tail.txt", text: source, maxCharacters: 900, contextCharacters: 20)

        XCTAssertEqual(chunks.map(\.rawText).joined(), source)
        XCTAssertTrue(chunks.allSatisfy { $0.rawText.count <= 900 })
        XCTAssertTrue(chunks.allSatisfy { !$0.source.isEmpty })
    }

    func testLeadingBlankLinesBeforeSectionHeadingDoNotCreateEmptyChunk() {
        let source = "\n\n\n第一夜\n本文。"
        let chunks = TextChunker.makeChunks(fileIndex: 0, fileName: "夢十夜.txt", text: source, maxCharacters: 900, contextCharacters: 0)

        XCTAssertEqual(chunks.map(\.rawText).joined(), source)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { !$0.source.isEmpty })
        XCTAssertEqual(chunks.first?.leadingWhitespace, "\n\n\n")
        XCTAssertTrue(chunks.first?.source.hasPrefix("第一夜") == true)
    }

    func testLargeWhitespaceAndShortTailPreserveLosslessBoundedBodies() {
        let blankLineCounts = [0, 1, 3, 256, 257, 512, 513, 1_024, 1_475]
        let tailLengths = [1, 3, 32, 50]
        for blankLineCount in blankLineCounts {
            for tailLength in tailLengths {
                let tail = String(repeating: "終", count: tailLength)
                let source = String(repeating: "甲", count: 600) + "\n" + String(repeating: "\n", count: blankLineCount) + tail
                let chunks = TextChunker.makeChunks(fileIndex: 0, fileName: "whitespace.txt", text: source, maxCharacters: 256, contextCharacters: 0)

                XCTAssertEqual(chunks.map(\.rawText).joined(), source, "blank lines: \(blankLineCount), tail: \(tailLength)")
                XCTAssertTrue(chunks.allSatisfy { !$0.source.isEmpty && $0.source.count <= 256 }, "blank lines: \(blankLineCount), tail: \(tailLength)")
            }
        }
    }

    func testBlankPrefixBeforeFinalChapterPreservesSectionMetadata() async throws {
        let source = "第一夜\n" + String(repeating: "甲", count: 251) + "\n\n\n\n第二夜\n短い本文。"
        let chunks = TextChunker.makeChunks(fileIndex: 0, fileName: "夢十夜.txt", text: source, maxCharacters: 256, contextCharacters: 0)
        XCTAssertEqual(chunks.map(\.rawText).joined(), source)
        XCTAssertTrue(chunks.allSatisfy { !$0.source.isEmpty && $0.source.count <= 256 })

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pipeline = TranslationPipeline(store: JobStore(rootURL: root), client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: MockLMStudioTransport()))
        let job = try await pipeline.createOutlineJob(name: "Chapter boundary", sources: [SourceDocument(name: "夢十夜.txt", text: source)], series: false, settings: AppSettings(maxChunkCharacters: 256))
        let secondNight = try XCTUnwrap(job.sections?.first { $0.title == "第二夜" })
        let secondNightChunk = try XCTUnwrap(job.chunks.first { $0.source.hasPrefix("第二夜") })

        XCTAssertEqual(job.chunks.map(\.rawText).joined(), source)
        XCTAssertEqual(secondNightChunk.sectionID, secondNight.id)
        XCTAssertEqual(secondNightChunk.sectionTitle, "第二夜")
        XCTAssertEqual(secondNightChunk.leadingWhitespace, "\n\n\n")
    }

    func testShortFinalChunkPreservesInitialBoundaryAroundAbbreviation() {
        let title = "Dr. Watson"
        let firstChunk = String(repeating: "x", count: 60) + title + String(repeating: "y", count: 186)
        let source = firstChunk + String(repeating: "z", count: 44)
        let chunks = TextChunker.makeChunks(fileIndex: 0, fileName: "abbreviation.txt", text: source, maxCharacters: 256, contextCharacters: 0)

        XCTAssertEqual(chunks.map(\.rawText).joined(), source)
        XCTAssertEqual(chunks.map(\.source.count), [256, 44])
        XCTAssertTrue(chunks[0].source.contains(title))
    }

    func testLeadingNewlinesKeepShortNextSceneSeparate() {
        let firstScene = String(repeating: "甲", count: 256)
        let nextScene = "次の場面。"
        let source = firstScene + String(repeating: "\n", count: 256) + nextScene
        let chunks = TextChunker.makeChunks(fileIndex: 0, fileName: "scenes.txt", text: source, maxCharacters: 256, contextCharacters: 0)

        XCTAssertEqual(chunks.map(\.rawText).joined(), source)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[0].source, firstScene)
        XCTAssertEqual(chunks[1].leadingWhitespace, String(repeating: "\n", count: 256))
        XCTAssertEqual(chunks[1].source, nextScene)
        XCTAssertTrue(chunks.allSatisfy { !$0.source.isEmpty && $0.source.count <= 256 })
    }

    func testZeroChunkContextIsEmptyOnBothSides() {
        let source = String(repeating: "a", count: 600)
        let chunks = TextChunker.makeChunks(fileIndex: 0, fileName: "context.txt", text: source, maxCharacters: 256, contextCharacters: 0)

        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { $0.previousTail.isEmpty && $0.nextHead.isEmpty })
    }

    func testExplicitJapaneseNightHeadingsRemainOrderedAndExposeMetadata() async throws {
        let source = "前書き\n\n第一夜\n腕組みをして枕元に坐っていると\n\n第二夜\nその晩から\n"
        let sections = TextChunker.detectSections(fileIndex: 0, fileName: "夢十夜.txt", text: source)
        XCTAssertEqual(sections.map(\.title), ["前書き", "第一夜", "第二夜"])
        XCTAssertEqual(sections.map(\.marker), ["前書き", "第一夜", "第二夜"])
        XCTAssertEqual(sections.map(\.startOffset), sections.map(\.startOffset).sorted())
        XCTAssertTrue(source[ source.index(source.startIndex, offsetBy: sections[1].startOffset)..<source.index(source.startIndex, offsetBy: sections[1].endOffset) ].hasPrefix("第一夜"))
        let chunks = TextChunker.makeChunks(fileIndex: 0, fileName: "夢十夜.txt", text: source, maxCharacters: 100, contextCharacters: 0)
        XCTAssertEqual(chunks.map(\.rawText).joined(), source)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pipeline = TranslationPipeline(store: JobStore(rootURL: root), client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: MockLMStudioTransport()))
        let job = try await pipeline.createOutlineJob(name: "夢十夜", sources: [SourceDocument(name: "夢十夜.txt", text: source)], series: false, settings: AppSettings(maxChunkCharacters: 256))
        XCTAssertEqual(job.sections?.map(\.title), sections.map(\.title))
        XCTAssertTrue(job.chunks.contains { $0.sectionTitle == "第一夜" })
        XCTAssertTrue(job.chunks.contains { $0.sectionTitle == "第二夜" })
    }
}

final class JobModelOutputCacheTests: XCTestCase {
    func testInterleavedChunkStreamsKeepTextAndCompletionSeparate() {
        var cache = JobModelOutputCache()
        let id = UUID()
        let role = "审校"
        cache.begin(jobID: id, role: role, chunkIndex: 0)
        cache.begin(jobID: id, role: role, chunkIndex: 1)
        cache.append(jobID: id, role: role, kind: "content", text: "A", chunkIndex: 0)
        cache.append(jobID: id, role: role, kind: "reasoning", text: "思考", chunkIndex: 1)
        cache.append(jobID: id, role: role, kind: "content", text: "B", chunkIndex: 1)
        cache.append(jobID: id, role: role, kind: "content", text: "C", chunkIndex: 0)
        cache.finish(jobID: id, role: role, chunkIndex: 1)
        XCTAssertEqual(cache.chunkOutputs(for: id, role: role).map(\.content), ["AC", "B"])
        XCTAssertEqual(cache.chunkOutputs(for: id, role: role).map(\.reasoning), ["", "思考"])
        XCTAssertEqual(cache.chunkOutputs(for: id, role: role).map(\.isInProgress), [true, false])
        cache.begin(jobID: id, role: role, chunkIndex: 1)
        XCTAssertEqual(cache.chunkOutputs(for: id, role: role).map(\.content), ["AC", ""])
        cache.remove(jobID: id)
        XCTAssertTrue(cache.chunkOutputs(for: id, role: role).isEmpty)
    }

    func testModelOutputIsRetainedPerJobAndResetPerAgent() {
        let firstJobID = UUID()
        let secondJobID = UUID()
        var cache = JobModelOutputCache()

        cache.begin(jobID: firstJobID, role: "主控")
        cache.append(jobID: firstJobID, role: "主控", kind: "reasoning", text: "推理")
        cache.append(jobID: firstJobID, role: "主控", kind: "content", text: "大纲")
        cache.begin(jobID: firstJobID, role: "翻译模型")
        cache.append(jobID: firstJobID, role: "翻译模型", kind: "content", text: "译文 A")
        cache.setActivity(jobID: firstJobID, text: "翻译第 1 段")
        cache.begin(jobID: secondJobID, role: "翻译模型")
        cache.append(jobID: secondJobID, role: "翻译模型", kind: "content", text: "译文 B")
        cache.setActivity(jobID: secondJobID, text: "评审第 2 段")

        XCTAssertEqual(cache.output(for: firstJobID), JobModelOutput(activity: "翻译第 1 段", controllerReasoning: "推理", controllerOutput: "大纲", isControllerOutputInProgress: true, translator: "译文 A"))
        XCTAssertEqual(cache.output(for: secondJobID), JobModelOutput(activity: "评审第 2 段", translator: "译文 B"))
        XCTAssertTrue(cache.output(for: firstJobID).isControllerOutputInProgress)
        XCTAssertEqual(cache.activity(for: firstJobID, fallback: "已完成"), "翻译第 1 段")
        XCTAssertEqual(cache.activity(for: secondJobID, fallback: "已完成"), "评审第 2 段")

        cache.begin(jobID: firstJobID, role: "主控")
        cache.completeController(jobID: firstJobID)
        XCTAssertEqual(cache.output(for: firstJobID), JobModelOutput(activity: "翻译第 1 段", translator: "译文 A"))
        cache.remove(jobID: firstJobID)
        XCTAssertEqual(cache.output(for: firstJobID), JobModelOutput())
        XCTAssertEqual(cache.activity(for: firstJobID, fallback: "已完成"), "已完成")
    }
}

final class QualityAndPromptTests: XCTestCase {
    func testCurrentTranslationPrefersFinalOverAttemptHistory() {
        let attempts = [
            TranslationAttempt(translation: "首次译文"),
            TranslationAttempt(translation: "通过的重译")
        ]
        let completed = TranslationChunk(index: 0, fileIndex: 0, fileName: "story.txt", source: "source", attempts: attempts, finalTranslation: "通过的重译")
        let inProgress = TranslationChunk(index: 1, fileIndex: 0, fileName: "story.txt", source: "source", attempts: attempts)

        XCTAssertEqual(completed.currentTranslation, "通过的重译")
        XCTAssertEqual(inProgress.currentTranslation, "通过的重译")
        XCTAssertEqual(completed.translation(forAttempt: nil), "通过的重译")
        XCTAssertEqual(completed.translation(forAttempt: 0), "首次译文")
        XCTAssertEqual(completed.translation(forAttempt: 20), "通过的重译")
    }

    func testDeterministicChecksFindEmptyLeakTermsAndParagraphMismatch() {
        let glossary = [GlossaryEntry(source: "Fen", target: "老芬", category: "人名")]
        let empty = TranslationQuality.inspect(source: "Fen entered.", translation: "  ", sourceLanguage: "英语", glossary: glossary, previousTranslation: "")
        XCTAssertTrue(empty.hardFailures.contains { $0.message == "译文为空" })

        let leaked = TranslationQuality.inspect(source: "Fen entered.", translation: "【源文】hello\nextra\nmore\nend", sourceLanguage: "英语", glossary: glossary, previousTranslation: "")
        XCTAssertTrue(leaked.hardFailures.contains { $0.message.contains("提示词泄漏") })
        XCTAssertTrue(leaked.findings.contains { $0.message.contains("术语缺失") })
        XCTAssertTrue(leaked.findings.contains { $0.message.contains("段落数不一致") })
    }

    func testRepeatedRunIsHardFailure() {
        let repeated = String(repeating: "这是一段不断重复的文本。", count: 6)
        let report = TranslationQuality.inspect(source: "原文", translation: repeated, sourceLanguage: "日语", glossary: [], previousTranslation: "")
        XCTAssertTrue(report.hardFailures.contains { $0.message.contains("连续重复") })
    }

    func testLengthAndResidualScriptChecksAreLimitedToChineseTargets() {
        let source = [
            "The old house stood beside a river.",
            "Anna carried the blue letter upstairs.",
            "Rain covered the narrow road.",
            "Tomorrow the garden would bloom again.",
            "She waited until the clock struck midnight.",
            "Beyond the hill, a train crossed the valley."
        ].joined(separator: " ")
        let translation = [
            "La vieille maison se dressait près d'une rivière.",
            "Anna monta avec la lettre bleue.",
            "La pluie recouvrait la route étroite.",
            "Le jardin fleurirait de nouveau demain.",
            "Elle attendit que l'horloge sonne minuit.",
            "Au-delà de la colline, un train traversa la vallée."
        ].joined(separator: " ")
        let french = TranslationQuality.inspect(source: source, translation: translation, sourceLanguage: "English", targetLanguage: "French", glossary: [], previousTranslation: "")
        XCTAssertFalse(french.hardFailures.contains { $0.message.contains("长度比异常") })
        XCTAssertFalse(french.hardFailures.contains { $0.message.contains("残留原文字符比例") })

        let chinese = TranslationQuality.inspect(source: source, translation: translation, sourceLanguage: "English", targetLanguage: "简体中文", glossary: [], previousTranslation: "")
        XCTAssertTrue(chinese.hardFailures.contains { $0.message.contains("长度比异常") })
        XCTAssertTrue(chinese.hardFailures.contains { $0.message.contains("残留原文字符比例") })

        for alias in ["汉语", "Mandarin", "zh-Hans-CN", "zh_Hant_TW"] {
            let report = TranslationQuality.inspect(source: source, translation: translation, sourceLanguage: "English", targetLanguage: alias, glossary: [], previousTranslation: "")
            XCTAssertTrue(report.hardFailures.contains { $0.message.contains("长度比异常") }, "Chinese length rules should apply to \(alias)")
            XCTAssertTrue(report.hardFailures.contains { $0.message.contains("残留原文字符比例") }, "Chinese script rules should apply to \(alias)")
        }

        let pinyin = "Lao fangzi pangbian you yi tiao he. Anna dai zhe lanse de xin shang lou. Yu man le xiazhai de zhai lu. Mingtian huayuan hui zai ci kaihua. Ta deng dao zhongbiao xiang guo lingchen. Shanling na bian, yi lie huoche chuan guo shangu."
        for romanizedTarget in ["Hanyu Pinyin", "cmn-Latn", "zh-Latn"] {
            let report = TranslationQuality.inspect(source: source, translation: pinyin, sourceLanguage: "English", targetLanguage: romanizedTarget, glossary: [], previousTranslation: "")
            XCTAssertFalse(report.hardFailures.contains { $0.message.contains("长度比异常") }, "Han-script length rules should not apply to \(romanizedTarget)")
            XCTAssertFalse(report.hardFailures.contains { $0.message.contains("残留原文字符比例") }, "Han-script script rules should not apply to \(romanizedTarget)")
        }
    }

    func testFallbackReviewUsesDesignScorePolicy() {
        let failed = QualityReport(findings: [.init(message: "截断", hard: true)])
        XCTAssertEqual(TranslationQuality.fallbackReview(for: failed).score, 30)
        let soft = QualityReport(findings: [.init(message: "段落", penalty: 5)])
        XCTAssertEqual(TranslationQuality.fallbackReview(for: soft).score, 80)
    }

    func testGlossaryPenaltyNeverExceedsTwentyPoints() {
        let terms = ["Alpha", "Beta", "Gamma", "Delta", "Epsilon", "Zeta"].map { GlossaryEntry(source: $0, target: "译名") }
        let report = TranslationQuality.inspect(source: "Alpha Beta Gamma Delta Epsilon Zeta", translation: "完全不同", sourceLanguage: "英语", glossary: terms, previousTranslation: "")
        XCTAssertEqual(report.findings.filter { $0.message.contains("术语缺失") }.reduce(0) { $0 + $1.penalty }, 20)
    }

    func testEnglishGlossaryUsesWordBoundaries() {
        let guide = TranslationGuide(terms: [GlossaryEntry(source: "Fen", target: "老芬")])
        XCTAssertTrue(PromptBuilder.relevantGlossary(in: "Fen opened the door.", guide: guide).count == 1)
        XCTAssertTrue(PromptBuilder.relevantGlossary(in: "The fence was high.", guide: guide).isEmpty)
        let cjkGuide = TranslationGuide(terms: [GlossaryEntry(source: "田中", target: "田中")])
        XCTAssertEqual(PromptBuilder.relevantGlossary(in: "田中さんが来た。", guide: cjkGuide).count, 1)
    }

    func testControllerPromptsRetainPlannerAndReviewerRules() {
        let person = CharacterEntry(source: "Alice", target: "爱丽丝", gender: "女", role: "主角", voice: "冷静", aliases: [GlossaryAlias(source: "Al", target: "爱丽")])
        let guide = TranslationGuide(characters: [person], rules: ["保留原意"])
        let chunk = TranslationChunk(index: 0, fileIndex: 0, fileName: "story.txt", source: "Alice spoke.")
        let planner = PromptBuilder.planner(text: chunk.source, windowIndex: 1, windowCount: 1, existing: nil, settings: AppSettings())
        let reviewer = PromptBuilder.reviewer(chunk: chunk, translation: "爱丽丝说。", guide: guide, settings: AppSettings(), qualityFindings: [])
        XCTAssertTrue(planner.user.contains("gender 只能是男、女、未知"))
        XCTAssertTrue(planner.user.contains("仅含 source/target"))
        XCTAssertFalse(planner.user.contains("section_id"))
        XCTAssertTrue(reviewer.user.contains("accuracy忠实度"))
        XCTAssertTrue(reviewer.user.contains("source 逐字引用问题原文"))
        XCTAssertTrue(reviewer.user.contains("revise"))
    }
}

final class JobActivityGuardTests: XCTestCase {
    func testActiveJobCannotBeMutatedOrReplacedUntilRunnerFinishes() {
        var guardState = JobActivityGuard()
        let active = UUID()
        let queued = UUID()
        XCTAssertTrue(guardState.begin(active))
        XCTAssertFalse(guardState.begin(queued))
        XCTAssertFalse(guardState.canMutate(active))
        XCTAssertTrue(guardState.canMutate(queued))
        guardState.finish(queued)
        XCTAssertFalse(guardState.canMutate(active))
        guardState.finish(active)
        XCTAssertTrue(guardState.canMutate(active))
        XCTAssertTrue(guardState.begin(queued))
    }
}

final class SerialJobQueueTests: XCTestCase {
    func testQueueIsFIFORejectsDuplicatesAndSupportsDeletion() {
        var queue = SerialJobQueue()
        let first = UUID()
        let removed = UUID()
        let last = UUID()
        XCTAssertTrue(queue.enqueue(first))
        XCTAssertTrue(queue.enqueue(removed))
        XCTAssertTrue(queue.enqueue(last))
        XCTAssertFalse(queue.enqueue(first))
        XCTAssertTrue(queue.remove(removed))
        XCTAssertEqual(queue.dequeue(), first)
        XCTAssertEqual(queue.dequeue(), last)
        XCTAssertNil(queue.dequeue())
    }

    func testPausedQueueKeepsLaterJobsPendingUntilExplicitResume() {
        var queue = SerialJobQueue()
        let active = UUID()
        let pending = UUID()
        XCTAssertTrue(queue.enqueue(active))
        XCTAssertTrue(queue.enqueue(pending))
        XCTAssertEqual(queue.dequeue(), active)
        XCTAssertEqual(queue.pendingIDs, [pending])
        XCTAssertEqual(queue.dequeue(), pending)
    }
}

final class TranslationTextMetricsTests: XCTestCase {
    func testCJKBudgetsUseRealScriptRangesAndNamesMatchInsideProse() {
        let chinese = String(repeating: "汉", count: 4_000)
        let japanese = String(repeating: "日本語かなカナ", count: 1_000)
        XCTAssertEqual(TranslationTextMetrics.estimatedTokens(chinese), 4_000)
        XCTAssertGreaterThanOrEqual(TranslationTextMetrics.estimatedTokens(japanese), 7_000)
        XCTAssertTrue(TranslationTextMetrics.containsSource("田中", in: "田中さんが歩いた。"))
        XCTAssertTrue(TranslationTextMetrics.containsSource("Alice", in: "Alice spoke."))
        XCTAssertFalse(TranslationTextMetrics.containsSource("Alice", in: "Malice spoke."))
    }
}

final class PersistenceAndPipelineTests: XCTestCase {
    func testJobStoreReloadsPersistedLogs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let jobID = UUID()
        let otherJobID = UUID()
        try await store.appendLog(jobID: jobID, message: "已完成第一个片段")
        let logURL = root.appendingPathComponent("jobs/\(jobID.uuidString)/events.log")
        let legacy = try JSONSerialization.data(withJSONObject: ["timestamp": "2026-01-01T00:00:00Z", "message": "旧格式活动"], options: [.prettyPrinted])
        let handle = try FileHandle(forWritingTo: logURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: legacy)
        try handle.write(contentsOf: Data([0x0A]))
        try handle.close()
        try await store.appendLog(jobID: otherJobID, message: "另一任务的活动")
        let lines = try await store.loadLog(jobID: jobID)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].contains("已完成第一个片段"))
        XCTAssertTrue(lines[1].contains("旧格式活动"))
        XCTAssertFalse(lines[0].contains("另一任务的活动"))
    }

    func testLargeCJKPromptsAreRejectedByClientBudgetBeforeRequest() async {
        let transport = MockLMStudioTransport()
        let client = LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport)
        for text in [String(repeating: "汉", count: 4_000), String(repeating: "日本語かなカナ", count: 600)] {
            do {
                _ = try await client.chat(model: "translator", prompt: ChatPrompt(system: "", user: text), temperature: 0.5, maxTokens: 1_000, contextLength: 4_096)
                XCTFail("Expected the CJK-heavy prompt to exceed the available context")
            } catch is LMStudioError {
                XCTAssertTrue(transport.recordedRequests.isEmpty)
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testJobStoreRoundTripAndPartialOutput() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let chunk = TranslationChunk(index: 0, fileIndex: 0, fileName: "story.txt", source: "hello", leadingWhitespace: "\n", trailingWhitespace: "\n", status: .pending)
        let job = TranslationJob(name: "Story", series: false, sourceFiles: [SourceDocument(name: "story.txt", text: "hello")], chunks: [chunk])
        try await store.save(job)
        let loaded = try await store.loadJob(id: job.id)
        XCTAssertEqual(loaded?.id, job.id)
        XCTAssertEqual(loaded?.status, job.status)
        XCTAssertEqual(loaded?.chunks, job.chunks)
        XCTAssertEqual(loaded?.sourceFiles, job.sourceFiles)
        let output = await store.output(for: job, fileIndex: 0)
        XCTAssertEqual(output, "\n【待翻译：片段 1】\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("jobs/\(job.id.uuidString)/chunks/00001.json").path))
    }

    func testOutputByJobIDReloadsTheLatestPersistedTranslation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let chunk = TranslationChunk(index: 0, fileIndex: 0, fileName: "story.txt", source: "hello", status: .done, finalTranslation: "初稿")
        var job = TranslationJob(name: "Fresh output", series: false, sourceFiles: [SourceDocument(name: "story.txt", text: "hello")], chunks: [chunk])
        try await store.save(job)
        let first = try await store.output(jobID: job.id, fileIndex: 0)
        XCTAssertEqual(first, "初稿")

        job.chunks[0].finalTranslation = "最新译文"
        try await store.save(job)
        let latest = try await store.output(jobID: job.id, fileIndex: 0)
        XCTAssertEqual(latest, "最新译文")
    }

    func testSameBasenameSourcesKeepSeparateOutputArtifacts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let first = TranslationChunk(index: 0, fileIndex: 0, fileName: "chapter.txt", source: "first", status: .done, finalTranslation: "第一份译文")
        let second = TranslationChunk(index: 1, fileIndex: 1, fileName: "chapter.txt", source: "second", status: .done, finalTranslation: "第二份译文")
        let job = TranslationJob(name: "Duplicate basenames", series: true, sourceFiles: [
            SourceDocument(name: "chapter.txt", text: "first source"),
            SourceDocument(name: "chapter.txt", text: "second source")
        ], chunks: [first, second])

        try await store.save(job)

        let outputDirectory = root.appendingPathComponent("jobs/\(job.id.uuidString)/output", isDirectory: true)
        let outputFiles = try FileManager.default.contentsOfDirectory(at: outputDirectory, includingPropertiesForKeys: nil).sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertEqual(outputFiles.count, 2)
        XCTAssertEqual(outputFiles.map(\.lastPathComponent), ["01-chapter.zh.txt", "02-chapter.zh.txt"])
        let contents = try outputFiles.map { try String(contentsOf: $0, encoding: .utf8) }
        XCTAssertEqual(contents, ["第一份译文", "第二份译文"])
    }

    func testPipelineRunsPlannerScoutTranslatorReviewerAndPersistsCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport()
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", maxChunkCharacters: 2_000, pauseAfterOverview: false)
        let client = LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport)
        let pipeline = TranslationPipeline(store: store, client: client)
        let job = try await pipeline.createOutlineJob(name: "Smoke", sources: [SourceDocument(name: "story.txt", text: "Hello there.")], series: false, settings: settings)
        let finished = try await pipeline.run(jobID: job.id, settings: settings)

        XCTAssertEqual(finished.status, .completed)
        XCTAssertEqual(finished.completedCount, 1)
        XCTAssertEqual(finished.chunks[0].finalTranslation, "你好。")
        XCTAssertEqual(finished.chunks[0].attempts.first?.review?.score, 100)
        XCTAssertEqual(finished.chunks[0].attempts.first?.origin, .model)
        XCTAssertEqual(finished.chunks[0].attempts.first?.review?.modelReviewed, true)
        XCTAssertFalse(finished.chunks[0].attempts.first?.isManualEdit ?? true)
        XCTAssertEqual(Set((finished.agentOutputSnapshots ?? []).map(\.role)), Set(["planner", "scout", "reviewer"]))
        XCTAssertTrue(finished.agentOutputSnapshots?.allSatisfy { !$0.rawJSON.isEmpty && !$0.structuredJSON.isEmpty } == true)
        let persistedJob = try await store.loadJob(id: finished.id)
        let persisted = try XCTUnwrap(persistedJob)
        XCTAssertEqual(Set((persisted.agentOutputSnapshots ?? []).map(\.role)), Set(["planner", "scout", "reviewer"]))
        let output = await store.output(for: finished, fileIndex: 0)
        XCTAssertEqual(output, "你好。")
        let routes = transport.recordedRequests.map { $0.url?.path ?? "" }
        XCTAssertTrue(routes.contains("/api/v1/models"))
        XCTAssertTrue(routes.contains("/api/v1/models/load"))
        XCTAssertTrue(routes.contains("/api/v1/models/unload"))
        XCTAssertTrue(routes.contains("/v1/chat/completions"))
        let chatBodies = transport.recordedRequests.filter { $0.url?.path == "/v1/chat/completions" }.compactMap { request in
            try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        }
        let translatorBody = try XCTUnwrap(chatBodies.first { $0["model"] as? String == "translator" })
        XCTAssertEqual(translatorBody["reasoning_effort"] as? String, "none")
        XCTAssertNotNil(chatBodies.first { $0["response_format"] != nil })
    }

    func testVLLMRetriesEmptyLengthCompletionsWithoutThinkingAndContinuesToTranslation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport { user in
            if user.contains("通读原文") || user.contains("【源文】") { return "" }
            return nil
        }
        let recoveringTransport = MockLMStudioTransport(
            chatResponses: ["", plannerTestJSON(plannerTestGuide()),
                            #"{"summary":"主人公打招呼。","new_terms":[],"translation_notes":[],"memory":"暂未发现伏笔。"}"#, "", "你好。"],
            chatFinishReasons: ["length", "stop", "stop", "length", "stop"]
        )
        var settings = AppSettings(provider: .vllm, controllerModel: "qwen4", modelMode: .single,
                                   plannerReadReasoning: .high, plannerReadThinkingTokens: 10_000)
        settings.controllerModelReasoning = .medium
        let sources = [SourceDocument(name: "test.txt", text: "こんにちは。")]
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: recoveringTransport))
        let job = try await pipeline.createOutlineJob(name: "Retry", sources: sources, series: false, settings: settings)
        let result = try await pipeline.run(jobID: job.id, settings: settings)
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.chunks.first?.finalTranslation, "你好。")
        XCTAssertEqual(result.chunks.first?.attempts.count, 1)
        let requests = recoveringTransport.recordedRequests.compactMap { request in
            try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        }
        XCTAssertEqual(requests.map { $0["reasoning_effort"] as? String }, ["high", "none", "medium", "medium", "none", "medium"])
        XCTAssertEqual(requests.compactMap { ($0["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"] }, [false, false])
        XCTAssertEqual(requests.compactMap { $0["thinking_token_budget"] as? Int }, [10_000])
        XCTAssertTrue(requests.allSatisfy { $0["max_tokens"] == nil })

        let failingPipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport))
        let failing = try await failingPipeline.createOutlineJob(name: "Retry limit", sources: sources, series: false, settings: settings)
        do {
            _ = try await failingPipeline.run(jobID: failing.id, settings: settings)
            XCTFail("The request should fail after exhausting retries")
        } catch LMStudioError.emptyCompletion {
            let failed = try await store.loadJob(id: failing.id)
            XCTAssertEqual(failed?.status, .failed)
        }
        XCTAssertEqual(transport.recordedRequests.count, 3)
    }

    func testReasoningPreferencesFollowModelAndProviderAcrossSettingsRoundTrip() throws {
        let legacy = Data(#"{"provider":"vllm","controllerModel":"qwen4","translatorModel":"other","plannerReadReasoning":"high","plannerMergeReasoning":"medium","plannerReadThinkingTokens":6000}"#.utf8)
        var settings = try JSONDecoder().decode(AppSettings.self, from: legacy)
        XCTAssertEqual(settings.effectivePlannerReadReasoning, .high)
        XCTAssertEqual(settings.effectivePlannerMergeReasoning, .medium)
        XCTAssertEqual(settings.plannerReadThinkingTokens, 6_000)
        settings.controllerModelReasoning = .low
        settings.translatorModelReasoning = .off
        settings.controllerModel = "other"
        XCTAssertEqual(settings.effectivePlannerReadReasoning, .off)
        XCTAssertEqual(settings.plannerReadThinkingTokens, 0)
        settings.provider = .lmStudio
        XCTAssertEqual(settings.controllerModelReasoning, .standard)
        settings.controllerModelReasoning = .medium

        settings = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(settings.controllerModelReasoning, .medium)
        settings.provider = .vllm
        settings.controllerModel = "qwen4"
        XCTAssertEqual(settings.controllerModelReasoning, .low)
        XCTAssertEqual(settings.translatorModelReasoning, .off)
        XCTAssertEqual(settings.effectivePlannerReadReasoning, .high)
        XCTAssertEqual(settings.plannerReadThinkingTokens, 6_000)
        settings.modelMode = .single
        XCTAssertEqual(settings.translatorModelReasoning, .low)
    }

    func testVLLMSingleModelTranslatesChaptersInPreparedOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport()
        let client = LMStudioClient(baseURL: "https://example.test/llm/v1/", apiToken: "test-vllm-key", provider: .vllm, transport: transport)
        let models = try await client.testConnection()
        XCTAssertEqual(models.map(\.key), ["served/model"])
        XCTAssertNil(models.first?.maxModelLength)
        let pipeline = TranslationPipeline(store: store, client: client)
        var settings = AppSettings(provider: .vllm, controllerModel: "served/model", translatorModel: "unused",
                                   modelMode: .single, controllerContext: 128_000, translatorContext: 512)
        for role in SystemPromptRole.allCases { settings.setSystemPrompt("CUSTOM \(role.rawValue)", for: role) }
        var order = ChapterImportOrder()
        order.append([URL(fileURLWithPath: "/chapters/02.txt"), URL(fileURLWithPath: "/chapters/01.txt")]) { _ in nil }
        let first = order.chapters[0].id
        let second = order.chapters[1].id
        XCTAssertTrue(order.move(second, to: first))
        let sources = order.chapters.map { SourceDocument(name: $0.url.lastPathComponent, text: "Chapter \($0.url.lastPathComponent).") }
        let job = try await pipeline.createOutlineJob(name: "Ordered", sources: sources, series: true, settings: settings)
        let finished = try await pipeline.run(jobID: job.id, settings: settings)
        XCTAssertEqual(finished.status, .completed)
        XCTAssertEqual(finished.sourceFiles.map(\.name), ["02.txt", "01.txt"])
        XCTAssertEqual(finished.chunks.map(\.fileIndex), [0, 1])
        XCTAssertEqual(finished.plannerCheckpoint?.completedWindows.map(\.fileIndex), [0, 1])

        let requests = transport.recordedRequests
        XCTAssertEqual(requests.first?.url?.path, "/llm/v1/models")
        XCTAssertEqual(requests.first?.httpMethod, "GET")
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer test-vllm-key" })
        let chats = requests.dropFirst()
        XCTAssertEqual(chats.count, 8)
        XCTAssertTrue(chats.allSatisfy { $0.httpMethod == "POST" && $0.url?.path == "/llm/v1/chat/completions" })
        let bodies = try chats.map { request -> [String: Any] in
            let data = try XCTUnwrap(request.httpBody)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        XCTAssertTrue(bodies.allSatisfy { ($0["model"] as? String) == "served/model" && $0["reasoning_effort"] == nil && $0["thinking"] == nil })
        XCTAssertTrue(bodies.allSatisfy { $0["max_tokens"] == nil && $0["max_completion_tokens"] == nil && $0["thinking_token_budget"] == nil })
        let prompts = bodies.compactMap { $0["messages"] as? [[String: String]] }
        for (tag, role): (String, SystemPromptRole) in [("通读原文", .planner), ("预读第", .scout), ("【源文】", .translator), ("审校第", .reviewer)] {
            let matched = prompts.filter { $0.last?["content"]?.contains(tag) == true }
            XCTAssertEqual(matched.count, 2)
            XCTAssertTrue(matched.allSatisfy { $0.first?["content"]?.hasPrefix("CUSTOM \(role.rawValue)") == true })
        }
        XCTAssertTrue(prompts.first { $0.last?["content"]?.contains("【源文】") == true }?.first?["content"]?.contains("【前情】") == true)
        XCTAssertEqual(PromptBuilder.memoryCompression("记忆", limit: 50, settings: settings).system, "CUSTOM memoryCompression")
        XCTAssertEqual(bodies.compactMap { ($0["response_format"] as? [String: Any])?["type"] as? String }, Array(repeating: "json_schema", count: 6))
        let translationPrompts = bodies.filter { $0["response_format"] == nil }
            .compactMap { ($0["messages"] as? [[String: String]])?.last?["content"] }
        XCTAssertEqual(translationPrompts.count, 2)
        XCTAssertTrue(translationPrompts.first?.contains("Chapter 02.txt.") == true)
        XCTAssertTrue(translationPrompts.last?.contains("Chapter 01.txt.") == true)
        let directory = root.appendingPathComponent("jobs/\(job.id.uuidString)/output")
        let outputNames = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(outputNames, ["01-02.zh.txt", "02-01.zh.txt"])
    }

    func testLMStudioSingleModelKeepsOneLoadedInstanceForBothRoles() async throws {
        let transport = MockLMStudioTransport(initiallyLoaded: ["translator": ("keep-me", 8_192)])
        let client = LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport)
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator",
                                   modelMode: .single, controllerContext: 8_192, translatorContext: 32_768)
        try await ModelScheduler.prepare(role: "controller", settings: settings, client: client)
        try await ModelScheduler.prepare(role: "translator", settings: settings, client: client)
        let management = transport.recordedRequests.filter { $0.httpMethod == "POST" }
        XCTAssertEqual(management.map { $0.url?.path }, ["/api/v1/models/load"])
        let data = try XCTUnwrap(management.first?.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "controller")
        XCTAssertEqual(body["context_length"] as? Int, 8_192)
    }

    func testVLLMPlannerRestartsIncompleteOutlineWhenTheServerChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let settings = AppSettings(provider: .vllm, controllerModel: "shared-id", modelMode: .single, pauseAfterOverview: true)
        let firstClient = LMStudioClient(baseURL: "https://first.example.test/v1", provider: .vllm,
                                         transport: MockLMStudioTransport(cancelChatWhenUserContains: "SECOND_CHAPTER_MARKER"))
        let first = TranslationPipeline(store: store, client: firstClient)
        let sources = [SourceDocument(name: "1.txt", text: "FIRST_CHAPTER_MARKER"),
                       SourceDocument(name: "2.txt", text: "SECOND_CHAPTER_MARKER")]
        let job = try await first.createOutlineJob(name: "Chapters", sources: sources, series: true, settings: settings)
        let interrupted = try await first.run(jobID: job.id, settings: settings)
        XCTAssertEqual(interrupted.status, .paused)
        XCTAssertEqual(interrupted.plannerCheckpoint?.nextFileIndex, 1)

        let secondTransport = MockLMStudioTransport()
        let secondClient = LMStudioClient(baseURL: "https://second.example.test/v1", provider: .vllm, transport: secondTransport)
        let second = TranslationPipeline(store: store, client: secondClient)
        let finished = try await second.run(jobID: job.id, settings: settings)
        XCTAssertEqual(finished.status, .awaitingGuide)
        XCTAssertEqual(secondTransport.recordedRequests.count, 2)
        let resumedBody = try XCTUnwrap(secondTransport.recordedRequests.first?.httpBody)
        XCTAssertTrue(String(decoding: resumedBody, as: UTF8.self).contains("FIRST_CHAPTER_MARKER"))
        XCTAssertNotEqual(interrupted.plannerCheckpoint?.configurationDigest, finished.plannerCheckpoint?.configurationDigest)
    }

    func testInitialPlannerPreflightRequiresRoomForPromptsAndOutput() throws {
        let pipeline = TranslationPipeline(store: JobStore(), client: LMStudioClient(baseURL: "http://127.0.0.1:8000", provider: .vllm))
        var settings = AppSettings(provider: .vllm, controllerContext: 1_024)
        XCTAssertThrowsError(try pipeline.validateInitialPlannerContext(settings: settings))
        settings.controllerContext = 4_096
        XCTAssertNoThrow(try pipeline.validateInitialPlannerContext(settings: settings))
        settings.setSystemPrompt(String(repeating: "長", count: 4_000), for: .planner)
        XCTAssertThrowsError(try pipeline.validateInitialPlannerContext(settings: settings))
    }

    func testVLLMContextCanExceedTheFormerClientCeiling() throws {
        let settings = AppSettings(provider: .vllm, modelMode: .single, controllerContext: 2_500_000, translatorContext: 0)
        XCTAssertTrue(settings.hasValidContextLengths)
        let pipeline = TranslationPipeline(store: JobStore(), client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm))
        XCTAssertNoThrow(try pipeline.validateInitialPlannerContext(settings: settings))

        var invalidSettings = settings
        invalidSettings.controllerContext = 1_023
        XCTAssertFalse(invalidSettings.hasValidContextLengths)
    }

    func testVLLMDiscoveryKeepsAdvertisedContextAlongsideIDOnlyModels() async throws {
        let data = Data(#"{"data":[{"id":"long-model"},{"id":"other-model"},{"id":"long-model","max_model_len":2500000}]}"#.utf8)
        let transport = APIErrorEchoTransport(payload: HTTPPayload(data: data, statusCode: 200))
        let client = LMStudioClient(baseURL: "https://example.test", provider: .vllm, transport: transport)
        let models = try await client.models()
        XCTAssertEqual(models.map(\.key), ["long-model", "other-model"])
        XCTAssertEqual(models[0].maxModelLength, 2_500_000)
        XCTAssertNil(models[1].maxModelLength)
    }

    func testLongNovelProfileKeepsExpandedLimitsAndRetainsLongScoutMemory() async throws {
        let original = AppSettings(provider: .vllm, controllerModel: "served/model", modelMode: .single,
                                   controllerContext: 128_000, maxChunkCharacters: 32_768, contextCharacters: 8_192,
                                   memoryMaxCharacters: 6_144, summaryMaxCharacters: 1_200)
        let encoded = try JSONEncoder().encode(SettingsProfileFile(name: "Novel", settings: original))
        let settings = try JSONDecoder().decode(SettingsProfileFile.self, from: encoded).settings
        XCTAssertEqual(settings, original)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = MockLMStudioTransport(longScoutMemory: true)
        let client = LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport)
        let pipeline = TranslationPipeline(store: JobStore(rootURL: root), client: client)
        let job = try await pipeline.createOutlineJob(name: "Novel", sources: [SourceDocument(name: "01.txt", text: "Hello.")],
                                               series: false, settings: settings)
        let finished = try await pipeline.run(jobID: job.id, settings: settings)
        XCTAssertEqual(finished.status, .completed)
        XCTAssertEqual(finished.memory.count, 5_000)
    }

    func testLongJapaneseImportSizesChunksForTheConfiguredContext() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pipeline = TranslationPipeline(store: JobStore(rootURL: root), client: LMStudioClient(baseURL: "http://127.0.0.1:1234"))
        let source = String(repeating: "夢を見ていた。", count: 4_000)
        var settings = AppSettings(maxChunkCharacters: 32_768)
        let compact = try await pipeline.createOutlineJob(name: "Compact", sources: [SourceDocument(name: "01.txt", text: source)],
                                                   series: false, settings: settings)
        XCTAssertGreaterThan(compact.chunks.count, 1)
        XCTAssertEqual(compact.chunks.map(\.rawText).joined(), source)
        let scoutOutputBudget = 3_000 + settings.memoryMaxCharacters * 2
        for chunk in compact.chunks {
            let prompt = PromptBuilder.scout(chunk: chunk, index: chunk.index + 1, total: compact.chunks.count,
                                              guide: TranslationGuide(), memory: String(repeating: "記", count: 2_048), settings: settings)
            let promptTokens = TranslationTextMetrics.estimatedTokens(prompt.system + prompt.user)
            XCTAssertLessThan(promptTokens + scoutOutputBudget + 256, settings.controllerContext)
        }

        settings.provider = .vllm
        settings.controllerContext = 128_000
        let large = try await pipeline.createOutlineJob(name: "Large", sources: [SourceDocument(name: "01.txt", text: source)],
                                                 series: false, settings: settings)
        XCTAssertEqual(large.chunks.count, 1)
        XCTAssertEqual(large.chunks.first?.rawText, source)
    }

    func testSmallVLLMContextBalancesEnglishChunksAndChineseReview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let reviewInstructions = String(repeating: "检查每句译文是否忠于原文。", count: 360)
        let settings = AppSettings(provider: .vllm, controllerContext: 8_192,
                                   systemPrompts: [SystemPromptRole.reviewer.rawValue: reviewInstructions])
        let pipeline = TranslationPipeline(store: JobStore(rootURL: root), client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm))
        let source = String(repeating: "She walked through the garden and stopped at the gate. ", count: 3_700).trimmingCharacters(in: .whitespaces)
        let job = try await pipeline.createOutlineJob(name: "Garden", sources: [SourceDocument(name: "01.txt", text: source)],
                                               series: false, settings: settings)
        XCTAssertLessThan(job.chunks.count, 200)
        XCTAssertEqual(job.chunks.map(\.rawText).joined(), source)
        let largestChunk = try XCTUnwrap(job.chunks.max { $0.source.count < $1.source.count })
        let translation = String(repeating: "译", count: largestChunk.source.count)
        let prompt = PromptBuilder.reviewer(chunk: largestChunk, translation: translation,
                                            guide: TranslationGuide(), settings: settings, qualityFindings: [])
        let promptTokens = TranslationTextMetrics.estimatedTokens(prompt.system + prompt.user)
        XCTAssertLessThan(promptTokens + 768, settings.controllerContext)
    }

    func testPlannerRetriesMalformedStructuredResponse() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport(chatResponses: ["not JSON"])
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", maxChunkCharacters: 2_000, pauseAfterOverview: true)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))
        let job = try await pipeline.createOutlineJob(name: "Retry", sources: [SourceDocument(name: "story.txt", text: "Hello there.")], series: false, settings: settings)
        let awaiting = try await pipeline.run(jobID: job.id, settings: settings)
        XCTAssertEqual(awaiting.status, .awaitingGuide)
        let plannerCalls = transport.recordedRequests.filter { request in
            guard request.url?.path == "/v1/chat/completions",
                  let body = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any],
                  let messages = body["messages"] as? [[String: String]] else { return false }
            return messages.last?["content"]?.contains("通读原文") == true
        }
        XCTAssertEqual(plannerCalls.count, 2)
    }

    func testPlannerRetriesSemanticallyEmptyGuideBeforeCheckpoint() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let validGuide = TranslationGuide(
            titleZh: "测试作品",
            sourceLanguage: "日语",
            genre: "小说",
            synopsis: "主人公开始一段旅程。",
            style: TranslationStyle(narration: "第一人称", tone: "平实", diction: "自然", dialogue: "口语", punctuation: "中文标点"),
            rules: ["忠实原文", "术语一致", "保留段落"]
        )
        let validJSON = String(decoding: try JSONEncoder().encode(validGuide), as: UTF8.self)
        let transport = MockLMStudioTransport(chatResponses: ["{}", validJSON])
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", pauseAfterOverview: true)
        let pipeline = TranslationPipeline(store: JobStore(rootURL: root), client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))
        let job = try await pipeline.createOutlineJob(name: "Semantic retry", sources: [SourceDocument(name: "story.txt", text: "第一夜\n本文。")], series: false, settings: settings)
        let planned = try await pipeline.run(jobID: job.id, settings: settings)
        XCTAssertEqual(planned.status, .awaitingGuide)
        XCTAssertEqual(planned.guide?.titleZh, "测试作品")
        XCTAssertEqual(planned.plannerCheckpoint?.completedWindows.count, 1)
        let plannerCalls = transport.recordedRequests.filter { request in
            guard request.url?.path == "/v1/chat/completions",
                  let body = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any],
                  let messages = body["messages"] as? [[String: String]] else { return false }
            return messages.last?["content"]?.contains("通读原文") == true
        }
        XCTAssertEqual(plannerCalls.count, 2)
        XCTAssertTrue(plannerCalls.last?.httpBody.flatMap { String(data: $0, encoding: .utf8) }?.contains("必填字段") == true)
        XCTAssertNoThrow(try JSONDecoder().decode(TranslationGuide.self, from: Data("{}".utf8)))
    }

    func testInitialPlannerPersistsOnlySectionsWithKnownIDsAndExactEvidence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport()
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", pauseAfterOverview: true)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))
        let source = "第一夜\n主人公は目を覚ます。\n"
        let job = try await pipeline.createOutlineJob(name: "Section validation", sources: [SourceDocument(name: "story.txt", text: source)], series: false, settings: settings)
        let knownID = try XCTUnwrap(job.sections?.first?.id)
        let response = TranslationGuide(
            titleZh: "测试作品",
            sourceLanguage: "日语",
            genre: "小说",
            synopsis: "主人公醒来。",
            style: TranslationStyle(narration: "第一人称", tone: "平实", diction: "自然", dialogue: "口语", punctuation: "中文标点"),
            rules: ["忠实原文", "术语一致", "保留段落"],
            sections: [
                SectionInsight(sectionID: "unknown-section", sourceTitle: "错误", sectionType: "篇章", summary: "错误 ID", evidence: "第一夜"),
                SectionInsight(sectionID: knownID, sourceTitle: "第一夜", sectionType: "篇章", summary: "错误证据", evidence: "原文没有这句话。"),
                SectionInsight(sectionID: knownID, sourceTitle: "第一夜", sectionType: "独立篇章", summary: "主人公在夜间醒来。", evidence: "第一夜")
            ]
        )
        transport.enqueueChatResponses([String(decoding: try JSONEncoder().encode(response), as: UTF8.self)])

        let planned = try await pipeline.run(jobID: job.id, settings: settings)

        XCTAssertEqual(planned.guide?.sections, [SectionInsight(sectionID: knownID, sourceTitle: "第一夜", sectionType: "独立篇章", summary: "主人公在夜间醒来。", evidence: "第一夜")])
    }

    func testResumedTranslatedChunkIsReviewedWithoutRetranslating() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport()
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", maxChunkCharacters: 2_000, pauseAfterOverview: false)
        let chunk = TranslationChunk(index: 0, fileIndex: 0, fileName: "story.txt", source: "Hello there.", status: .reviewing, attempts: [TranslationAttempt(translation: "你好。", temperature: 0.5)])
        var job = TranslationJob(name: "Resume", series: false, sourceFiles: [SourceDocument(name: "story.txt", text: "Hello there.")], chunks: [chunk])
        job.guide = TranslationGuide(titleZh: "测试作品", sourceLanguage: "英语")
        try await store.save(job)

        let finished = try await TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport)).run(jobID: job.id, settings: settings)
        XCTAssertEqual(finished.status, .completed)
        XCTAssertEqual(finished.chunks[0].attempts.count, 1)
        XCTAssertEqual(finished.chunks[0].attempts[0].review?.verdict, "pass")
        let chatBodies = transport.recordedRequests.filter { $0.url?.path == "/v1/chat/completions" }.compactMap { request in
            try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        }
        XCTAssertEqual(chatBodies.count, 1)
        XCTAssertEqual(chatBodies[0]["model"] as? String, "controller")
    }

    func testReviewerRevisionTriggersBoundedRetryAndKeepsBestOutput() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let responses = [
            #"{"title_zh":"测试作品","source_language":"英语","genre":"小说","synopsis":"测试。","style":{"narration":"第三人称","tone":"平实","diction":"自然","dialogue":"口语","punctuation":"中文标点"},"characters":[],"terms":[],"rules":["忠实原文","术语一致","保留段落"]}"#,
            #"{"summary":"人物问候。","new_terms":[],"translation_notes":[],"memory":"人物见面并相互问候，故事刚刚开始。"}"#,
            "Hello.",
            #"{"scores":{"accuracy":4,"completeness":4,"terminology":4,"fluency":4,"style":4},"issues":[],"revision_instructions":["使用中文自然表达"],"verdict":"revise","comment":"需要润色。"}"#,
            "你好。",
            #"{"scores":{"accuracy":10,"completeness":10,"terminology":10,"fluency":10,"style":10},"issues":[],"revision_instructions":[],"verdict":"pass","comment":"通过。"}"#
        ]
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport(chatResponses: responses)
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", maxChunkCharacters: 2_000, maxRetries: 1, pauseAfterOverview: false)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))
        let job = try await pipeline.createOutlineJob(name: "Revision", sources: [SourceDocument(name: "story.txt", text: "Hello there.")], series: false, settings: settings)
        let finished = try await pipeline.run(jobID: job.id, settings: settings)
        XCTAssertEqual(finished.status, .completed)
        XCTAssertEqual(finished.chunks[0].attempts.count, 2)
        XCTAssertEqual(finished.chunks[0].attempts[0].review?.verdict, "revise")
        XCTAssertEqual(finished.chunks[0].attempts[1].review?.verdict, "pass")
        XCTAssertEqual(finished.chunks[0].finalTranslation, "你好。")
        let translatorPrompts = transport.recordedRequests.compactMap { request -> String? in
            guard request.url?.path == "/v1/chat/completions",
                  let body = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any],
                  body["model"] as? String == "translator",
                  let messages = body["messages"] as? [[String: String]] else { return nil }
            return messages.compactMap { $0["content"] }.joined(separator: "\n")
        }
        XCTAssertEqual(translatorPrompts.count, 2)
        XCTAssertFalse(translatorPrompts.first?.contains("使用中文自然表达") ?? true)
        XCTAssertTrue(translatorPrompts.last?.contains("修订要求：使用中文自然表达") ?? false)
        XCTAssertGreaterThan(finished.controllerTokens, 0)
        XCTAssertGreaterThan(finished.translatorTokens, 0)
    }

    func testAlignedSentencePlanValidatesIDsAndRestoresLayout() throws {
        let source = "　「行こう！」彼女は言った。\r\n\r\n\t僕はうなずいた。\n　星空\n"
        let plan = AlignedSentencePlan(source: source, language: "日语")
        XCTAssertEqual(plan.sentences.map(\.source), ["「行こう！」", "彼女は言った。", "僕はうなずいた。", "星空"])
        XCTAssertEqual(plan.batches(maxCharacters: 8).flatMap { $0.map(\.id) }, [1, 2, 3, 4])

        typealias Response = AlignedSentencePlan.Response
        let response = Response(sentences: [
            .init(id: 4, translation: "星空"), .init(id: 2, translation: "她说道。"),
            .init(id: 3, translation: "我点了点头。"), .init(id: 1, translation: "「走吧！」")
        ])
        XCTAssertNil(AlignedSentencePlan.validationError(for: response, expected: plan.sentences))
        XCTAssertEqual(plan.assemble(response).text, "　「走吧！」她说道。\r\n\r\n\t我点了点头。\n　星空\n")
        let invalidEntries: [Response.Entry] = [
            .init(id: 4, translation: "重复的编号"), .init(id: 5, translation: "不存在的编号"),
            .init(id: 1, translation: " "), .init(id: 1, translation: "句内\n换行")
        ]
        for entry in invalidEntries {
            let invalid = Response(sentences: [entry] + response.sentences.dropLast())
            XCTAssertNotNil(AlignedSentencePlan.validationError(for: invalid, expected: plan.sentences))
        }
        XCTAssertNotNil(AlignedSentencePlan.validationError(for: .init(sentences: []), expected: plan.sentences))

        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertFalse(legacy.sentenceAlignedTranslation)
        let settings = AppSettings(sentenceAlignedTranslation: true)
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertTrue(restored.sentenceAlignedTranslation)
    }

    func testAlignedSentencesSpanTextWrapsAndKeepParagraphBreaks() {
        let source = "第一章\r\n僕は昨日\r\n彼女と話した。次の日は雨だった。\r\n\r\n　窓の外を見た。"
        let plan = AlignedSentencePlan(source: source, language: "日语")
        XCTAssertEqual(plan.sentences.map(\.source), ["第一章", "僕は昨日\r\n彼女と話した。", "次の日は雨だった。", "窓の外を見た。"])
        let response = AlignedSentencePlan.Response(sentences: [
            .init(id: 1, translation: "第一章"), .init(id: 2, translation: "我昨天和她聊过。"),
            .init(id: 3, translation: "第二天是雨天。"), .init(id: 4, translation: "我望向窗外。")
        ])
        XCTAssertEqual(plan.assemble(response).text, "第一章\r\n我昨天和她聊过。第二天是雨天。\r\n\r\n　我望向窗外。")
    }

    func testAlignedSentencesPreserveDashLedSpeakerChanges() {
        let source = "――それなら僕は\n――もういい。"
        let plan = AlignedSentencePlan(source: source, language: "日语")
        XCTAssertEqual(plan.sentences.map(\.source), ["――それなら僕は", "――もういい。"])
        let response = AlignedSentencePlan.Response(sentences: [
            .init(id: 1, translation: "——那我"), .init(id: 2, translation: "——够了。")
        ])
        XCTAssertEqual(plan.assemble(response).text, "——那我\n——够了。")
    }

    func testAlignedSentencesPreserveUnpunctuatedLists() {
        let source = "買い物\n・りんご\n・牛乳\n* パン\n+ 卵"
        let plan = AlignedSentencePlan(source: source, language: "日语")
        XCTAssertEqual(plan.sentences.map(\.source), ["買い物", "・りんご", "・牛乳", "* パン", "+ 卵"])
        let response = AlignedSentencePlan.Response(sentences: [
            .init(id: 1, translation: "购物清单"), .init(id: 2, translation: "・苹果"),
            .init(id: 3, translation: "・牛奶"), .init(id: 4, translation: "* 面包"),
            .init(id: 5, translation: "+ 鸡蛋")
        ])
        XCTAssertEqual(plan.assemble(response).text, "购物清单\n・苹果\n・牛奶\n* 面包\n+ 鸡蛋")
    }

    func testSentenceAlignedTranslationRetriesInvalidIDsAndReviewsNumberedPairs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport(chatResponses: [
            plannerTestJSON(plannerTestGuide()),
            #"{"summary":"出发。","new_terms":[],"translation_notes":[],"memory":"她提议出发。"}"#,
            #"{"sentences":[{"id":1,"translation":"「走吧！」"},{"id":2,"translation":"她说道。"}]}"#,
            #"{"sentences":[{"id":1,"translation":"「走吧！」"},{"id":2,"translation":"她说道。"},{"id":2,"translation":"点头。"}]}"#,
            #"{"sentences":[{"id":3,"translation":"点了点头。"},{"id":2,"translation":"她说道。"},{"id":1,"translation":"「走吧！」"}]}"#,
            #"{"scores":{"accuracy":6,"completeness":6,"terminology":10,"fluency":8,"style":8},"issues":[],"revision_instructions":["第3句补回第一人称"],"verdict":"revise","comment":"第3句漏译主语。"}"#,
            #"{"sentences":[{"id":1,"translation":"「走吧！」"},{"id":2,"translation":"她说道。"},{"id":3,"translation":"我点了点头。"}]}"#,
            #"{"scores":{"accuracy":10,"completeness":10,"terminology":10,"fluency":10,"style":10},"issues":[],"revision_instructions":[],"verdict":"pass","comment":"通过。"}"#
        ])
        let settings = AppSettings(provider: .vllm, controllerModel: "controller", translatorModel: "translator",
                                   passScore: 100, maxRetries: 1, sentenceAlignedTranslation: true)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport))
        let source = SourceDocument(name: "chapter.txt", text: "「行こう！」彼女\nは\n言っ\nた。\n\n　僕はうなずいた。")
        let job = try await pipeline.createOutlineJob(name: "Aligned translation", sources: [source], series: false, settings: settings)
        _ = try await pipeline.run(jobID: job.id, settings: settings)

        let persisted = try await store.loadJob(id: job.id)
        let chunk = try XCTUnwrap(persisted?.chunks.first)
        XCTAssertEqual(persisted?.status, .completed)
        XCTAssertEqual(chunk.attempts.count, 2)
        XCTAssertEqual(chunk.attempts.first?.review?.verdict, "revise")
        XCTAssertEqual(chunk.attempts.last?.review?.verdict, "pass")
        XCTAssertEqual(chunk.reviewScore, 100)
        XCTAssertEqual(chunk.finalTranslation, "「走吧！」她说道。\n\n　我点了点头。")
        XCTAssertEqual(chunk.attempts.last?.sentencePairs?.last, .init(source: "僕はうなずいた。", translation: "我点了点头。"))

        let bodies = transport.recordedRequests.compactMap { request in
            try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        }
        let translatorBodies = bodies.filter { $0["model"] as? String == "translator" }
        XCTAssertEqual(translatorBodies.count, 4)
        for body in translatorBodies {
            let format = body["response_format"] as? [String: Any]
            XCTAssertEqual((format?["json_schema"] as? [String: Any])?["name"] as? String, "aligned_translation")
            XCTAssertNil(body["max_tokens"])
        }
        let userPrompts = bodies.compactMap { ($0["messages"] as? [[String: String]])?.last?["content"] }
        XCTAssertTrue(userPrompts.contains { $0.contains("缺少句子编号 3") })
        XCTAssertTrue(userPrompts.contains { $0.contains("句子编号 2 重复") })
        XCTAssertTrue(userPrompts.contains { $0.contains("修订要求：第3句补回第一人称") })
        XCTAssertEqual(userPrompts.filter { $0.contains("【逐句对照】") && $0.contains("僕はうなずいた。") }.count, 2)
    }

    func testStructuredTranslationSplitsAfterVisibleRetriesAndKeepsOriginalIDs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let firstHalf = #"{"sentences":[{"id":2,"translation":"风起了。"},{"id":1,"translation":"下雨了。"}]}"#
        let secondHalf = #"{"sentences":[{"id":4,"translation":"夜来了。"},{"id":3,"translation":"天黑了。"}]}"#
        let incomplete = #"{"sentences":[{"id":1,"translation":"下雨了。"}]}"#
        let source = SourceDocument(name: "story.txt", text: "雨が降った。\n風が吹いた。\n\n　日が暮れた。\n夜が来た。")
        let chunk = TranslationChunk(index: 0, fileIndex: 0, fileName: source.name, source: source.text, status: .scouted)
        let guide = TranslationGuide(titleZh: "测试", sourceLanguage: "日语")
        let settings = AppSettings(provider: .vllm, controllerModel: "controller", translatorModel: "translator",
                                   sentenceAlignedTranslation: true)

        for (lastReply, finishReason, succeeds) in [(incomplete, "stop", true), ("", "length", true), (incomplete, "stop", false)] {
            let firstBatch = ["not JSON", incomplete, lastReply, firstHalf]
            let responses = firstBatch + (succeeds ? [secondHalf] : [incomplete, incomplete, incomplete])
            let transport = MockLMStudioTransport(chatResponses: responses, chatFinishReasons: ["stop", "stop", finishReason])
            let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport))
            let job = TranslationJob(name: "Structured retry", series: false, sourceFiles: [source], chunks: [chunk], guide: guide)
            try await store.save(job)
            let events = StreamPreviewRecorder()
            do {
                _ = try await pipeline.run(jobID: job.id, settings: settings) { event in
                    switch event {
                    case .log(_, let message): events.record("log", message)
                    case .streamReset(_, _, _, let message): events.record("progress", message)
                    default: break
                    }
                }
                XCTAssertTrue(succeeds)
            } catch {
                XCTAssertFalse(succeeds)
                XCTAssertTrue(error.localizedDescription.contains("自动重试 2 次后仍失败"))
                XCTAssertTrue(error.localizedDescription.contains("句子编号 1 不在本次输入中"))
            }

            for kind in ["log", "progress"] {
                let messages = events.values.filter { $0.kind == kind }.map(\.text)
                XCTAssertTrue(messages.contains { $0.contains("自动重试 1/2") && $0.contains("JSON") })
                XCTAssertTrue(messages.contains { $0.contains("自动重试 2/2") && $0.contains("缺少句子编号") })
                XCTAssertTrue(messages.contains { $0.contains("改为 2 句和 2 句两批重试") })
            }
            let savedJob = try await store.loadJob(id: job.id)
            let saved = try XCTUnwrap(savedJob)
            XCTAssertEqual(saved.status, succeeds ? .completed : .failed)
            XCTAssertEqual(saved.chunks[0].attempts.count, succeeds ? 1 : 0)
            if succeeds {
                XCTAssertEqual(saved.chunks[0].finalTranslation, "下雨了。\n风起了。\n\n　天黑了。\n夜来了。")
                XCTAssertEqual(saved.chunks[0].attempts.last?.review?.verdict, "pass")
                XCTAssertEqual(saved.translatorTokens, 100)
            }

            let prompts = transport.recordedRequests.compactMap { request -> String? in
                guard let body = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any],
                      body["model"] as? String == "translator",
                      let messages = body["messages"] as? [[String: String]] else { return nil }
                return messages.last?["content"]
            }
            XCTAssertEqual(prompts.count, succeeds ? 5 : 7)
            let lastPrompt = try XCTUnwrap(prompts.last)
            let numberedSource = try XCTUnwrap(lastPrompt.components(separatedBy: "【源文】\n").dropFirst().first)
                .components(separatedBy: "\n\n【约束要求】").first ?? ""
            XCTAssertTrue(numberedSource.contains(#""id":3"#))
            XCTAssertTrue(numberedSource.contains(#""id":4"#))
            XCTAssertFalse(numberedSource.contains(#""id":1"#))
        }
    }

    func testOversizedSentenceReviewFlagsUnreviewedTranslation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator",
                                   controllerContext: 4_096, passScore: 80, maxRetries: 1, sentenceAlignedTranslation: true)
        let pairs = (1...160).map {
            SentenceTranslationPair(source: "第\($0)夜が来た。", translation: "第\($0)夜来临。")
        }
        let source = SourceDocument(name: "chapter.txt", text: pairs.map(\.source).joined())
        let translation = pairs.map(\.translation).joined()
        var attempt = TranslationAttempt(translation: translation)
        attempt.sentencePairs = pairs
        let chunk = TranslationChunk(index: 0, fileIndex: 0, fileName: source.name, source: source.text,
                                     status: .translated, attempts: [attempt])
        let guide = TranslationGuide(titleZh: "测试", sourceLanguage: "日语")
        let plainPrompt = PromptBuilder.reviewer(chunk: chunk, translation: translation, guide: guide,
                                               settings: settings, qualityFindings: [])
        XCTAssertLessThan(TranslationTextMetrics.estimatedTokens(plainPrompt.system + "\n" + plainPrompt.user) + 768,
                          settings.controllerContext)
        let transport = MockLMStudioTransport()
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: settings.baseURL, transport: transport))
        let prior = TranslationAttempt(translation: "先前审校过的译文。", review: TranslationReview(verdict: "revise", score: 79))
        for earlierAttempt in [nil, prior] {
            var candidate = chunk
            if let earlierAttempt { candidate.attempts.insert(earlierAttempt, at: 0) }
            let job = TranslationJob(name: "Imported alignment", series: false, sourceFiles: [source], chunks: [candidate], guide: guide)
            try await store.save(job)
            let finished = try await pipeline.run(jobID: job.id, settings: settings)
            let result = try XCTUnwrap(finished.chunks.first)
            XCTAssertEqual(result.attempts.count, candidate.attempts.count)
            XCTAssertEqual(result.status, .flagged)
            XCTAssertTrue(result.needsHumanReview)
            XCTAssertEqual(result.latestAttempt?.review?.modelReviewed, false)
            XCTAssertTrue(result.latestAttempt?.review?.comment.contains("主控上下文不足") == true)
            XCTAssertEqual(result.reviewScore, earlierAttempt?.review?.score)
            XCTAssertEqual(result.finalTranslation, earlierAttempt?.translation ?? translation)
        }
    }

    func testPassingRetryBecomesFinalEvenWhenRejectedDraftScoredHigher() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let pass80 = #"{"scores":{"accuracy":8,"completeness":8,"terminology":8,"fluency":8,"style":8},"issues":[],"revision_instructions":[],"verdict":"pass","comment":"通过。"}"#
        let transport = MockLMStudioTransport(chatResponses: ["通过后的译文。", pass80])
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", passScore: 70, maxRetries: 1, pauseAfterOverview: false)
        var rejectedAttempt = TranslationAttempt(translation: "高分但驳回的旧稿。", temperature: 0.5)
        rejectedAttempt.review = TranslationReview(verdict: "revise", comment: "尚未通过", score: 90)
        let chunk = TranslationChunk(index: 0, fileIndex: 0, fileName: "story.txt", source: "Hello there.", status: .scouted, attempts: [rejectedAttempt])
        var job = TranslationJob(name: "Accepted retry", series: false, sourceFiles: [SourceDocument(name: "story.txt", text: "Hello there.")], chunks: [chunk])
        job.guide = TranslationGuide(titleZh: "测试作品", sourceLanguage: "英语")
        job.status = .paused
        try await store.save(job)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))

        let finished = try await pipeline.run(jobID: job.id, settings: settings)

        XCTAssertEqual(finished.chunks[0].status, .done)
        XCTAssertEqual(finished.chunks[0].finalTranslation, "通过后的译文。")
        XCTAssertEqual(finished.chunks[0].reviewScore, 80)
    }

    func testFallbackRetainsLengthFinishReasonFromEarlierPart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let alphabet = Array("甲乙丙丁戊己庚辛壬癸子丑寅卯辰巳午未申酉戌亥春夏秋冬山川江河天地风云星月日夜雨雪草木花鸟鱼虫")
        func variedText(_ count: Int, seed: Int) -> String {
            var characters: [Character] = []
            characters.reserveCapacity(count)
            for index in 0..<count {
                let alphabetIndex: Int = (index * 7 + index / 11 + seed) % alphabet.count
                characters.append(alphabet[alphabetIndex])
            }
            return String(characters)
        }
        let source = String(repeating: "Original passage. ", count: 180)
        let store = JobStore(rootURL: root)
        let priorReview = TranslationReview(verdict: "revise", automaticChecks: [QualityFinding(message: "先前截断", hard: true)], score: 30)
        let attempts = (0..<2).map { _ -> TranslationAttempt in
            var attempt = TranslationAttempt(translation: "旧译文。", temperature: 0.5)
            attempt.review = priorReview
            return attempt
        }
        let partOne = variedText(1_700, seed: 1)
        let partTwo = variedText(600, seed: 5)
        let transport = MockLMStudioTransport(chatResponses: [partOne, partTwo], chatFinishReasons: ["length", "stop"])
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", maxRetries: 0, pauseAfterOverview: false)
        let chunk = TranslationChunk(index: 0, fileIndex: 0, fileName: "story.txt", source: source, status: .scouted, attempts: attempts)
        var job = TranslationJob(name: "Fallback finish reason", series: false, sourceFiles: [SourceDocument(name: "story.txt", text: source)], chunks: [chunk])
        job.guide = TranslationGuide(titleZh: "测试作品", sourceLanguage: "英语")
        job.status = .paused
        try await store.save(job)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))

        let finished = try await pipeline.run(jobID: job.id, settings: settings)

        let latest = try XCTUnwrap(finished.chunks[0].latestAttempt)
        XCTAssertEqual(latest.finishReason, "length")
        XCTAssertTrue(latest.review?.automaticChecks.contains { $0.message.contains("输出达到token上限") } == true)
        XCTAssertEqual(finished.chunks[0].status, .flagged)
    }

    func testBatchScoutsUseUpdatedGuideAndLaterTranslationUsesPriorDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = "龙王" + String(repeating: "甲", count: 130) + "。\n\n" + "龙王" + String(repeating: "乙", count: 130) + "。"
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport()
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", maxChunkCharacters: 256, batchSize: 2, passScore: 50, maxRetries: 0, pauseAfterOverview: false)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))
        let job = try await pipeline.createOutlineJob(name: "Batch context", sources: [SourceDocument(name: "story.txt", text: source)], series: false, settings: settings)
        XCTAssertEqual(job.chunks.count, 2)
        _ = try await pipeline.run(jobID: job.id, settings: settings)

        let chatBodies = transport.recordedRequests.filter { $0.url?.path == "/v1/chat/completions" }.compactMap { request in
            try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        }
        let messages: (Any?) -> [[String: String]] = { $0 as? [[String: String]] ?? [] }
        let secondScout = try XCTUnwrap(chatBodies.first { body in
            messages(body["messages"]).last?["content"]?.contains("预读第 2/") == true
        })
        XCTAssertTrue(messages(secondScout["messages"]).last?["content"]?.contains("龙王→龙王") == true)
        let secondTranslation = try XCTUnwrap(chatBodies.first { body in
            body["model"] as? String == "translator" && messages(body["messages"]).last?["content"]?.contains(String(repeating: "乙", count: 20)) == true
        })
        XCTAssertTrue(messages(secondTranslation["messages"]).first?["content"]?.contains("译王") == true)
    }

    func testRequestConcurrencyReachesLimitWhilePreservingSameFileContext() async throws {
        for limit in [1, 3, 16] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = JobStore(rootURL: root)
            let transport = ObservedChatTransport(firstWaveSize: limit)
            let settings = AppSettings(provider: .vllm, concurrentRequests: limit, maxRetries: 0)
            let sources = (0..<17).map { SourceDocument(name: "\($0).txt", text: "Opening of file \($0).") }
            var orderedChunks = sources.enumerated().map { index, source in
                TranslationChunk(index: index, fileIndex: index, fileName: source.name, source: source.text)
            }
            orderedChunks.append(TranslationChunk(index: 17, fileIndex: 16, fileName: sources[16].name, source: "Second scene of the last file."))
            var job = TranslationJob(name: "Concurrency", series: true, sourceFiles: sources, chunks: orderedChunks)
            job.guide = TranslationGuide(titleZh: "测试", sourceLanguage: "英语")
            try await store.save(job)
            let client = LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport)
            let pipeline = TranslationPipeline(store: store, client: client)

            let finished = try await pipeline.run(jobID: job.id, settings: settings)
            let peak = await transport.probe.peak
            let totalPeak = await transport.probe.totalPeak
            XCTAssertEqual(peak[.scout], 1)
            XCTAssertEqual(peak[.translation], limit)
            XCTAssertEqual(peak[.review], limit)
            XCTAssertEqual(totalPeak, limit)
            XCTAssertEqual(finished.chunks.map(\.index), Array(0..<18))
            XCTAssertTrue(finished.chunks.allSatisfy { $0.status == .done && $0.attempts.count == 1 })
            XCTAssertEqual(finished.totalTokens, 18 * 60)
            XCTAssertEqual(finished.memoryHistory.map(\.afterChunk), Array(0..<18))
            let requests = transport.base.recordedRequests.compactMap { request -> [[String: String]]? in
                let body = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                return body?["messages"] as? [[String: String]]
            }
            let second = try XCTUnwrap(requests.first {
                $0.last?["content"]?.contains("【源文】\nSecond scene of the last file.") == true
            })
            XCTAssertTrue(second.first?["content"]?.contains("【上文译文末尾】\n你好。") == true)
        }
    }

    func testParallelOutlineReadsOutOfOrderAndSynthesizesInSourceOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let releaseFirst = AsyncStream.makeStream(of: Void.self)
        let base = MockLMStudioTransport { user in
            guard user.contains("专名译法暂定") else { return nil }
            let first = user.contains("first.txt")
            let target = first ? "星灯" : "夜灯"
            return #"{"title_zh":"测试作品","source_language":"日语","genre":"小说","synopsis":"星灯再次出现。","style":{"narration":"第一人称","tone":"平实","diction":"自然","dialogue":"口语","punctuation":"中文标点"},"characters":[],"terms":[{"source":"星灯","target":"\#(target)","category":"物品","note":""}],"rules":["忠实原文","术语一致","保留段落"]}"#
        }
        let transport = ObservedChatTransport(base: base, firstWaveSize: 2) { user in
            if user.contains("专名译法暂定") && user.contains("first.txt") {
                for await _ in releaseFirst.stream {}
            }
        }
        let settings = AppSettings(provider: .vllm, concurrentRequests: 2, pauseAfterOverview: true,
                                   plannerReadReasoning: .low, plannerMergeReasoning: .high,
                                   plannerReadThinkingTokens: 4_000, plannerMergeThinkingTokens: 18_000)
        let client = LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport)
        let pipeline = TranslationPipeline(store: store, client: client)
        let sources = [
            SourceDocument(name: "first.txt", text: "星灯を見つけた。"),
            SourceDocument(name: "second.txt", text: "星灯が消えた。"),
            SourceDocument(name: "third.txt", text: "月が見えた。")
        ]
        let job = try await pipeline.createOutlineJob(name: "Plan", sources: sources, series: true, settings: settings)
        let planned = try await pipeline.run(jobID: job.id, settings: settings) { event in
            if case .snapshot(_, "大纲初读", let snapshot) = event, snapshot?.windowIndex == 2 {
                releaseFirst.continuation.finish()
            }
        }
        let peaks = await transport.probe.peak
        XCTAssertEqual(peaks[.plannerRead], 2)
        XCTAssertEqual(peaks[.plannerMerge], 1)
        XCTAssertEqual(planned.status, .awaitingGuide)
        XCTAssertEqual(planned.plannerCheckpoint?.completedWindows.map(\.fileIndex), [0, 1, 2])
        XCTAssertEqual(planned.plannerCheckpoint?.pendingDrafts, [:])
        XCTAssertEqual(planned.guide?.terms.map(\.target), ["星灯"])
        XCTAssertEqual(planned.controllerTokens, 100)

        let requests = try transport.base.recordedRequests.map { request in
            try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        }
        let prompts = try requests.map { request in
            let messages = try XCTUnwrap(request["messages"] as? [[String: String]])
            return try XCTUnwrap(messages.last?["content"])
        }
        XCTAssertTrue(prompts[0].contains("second.txt"))
        XCTAssertTrue(prompts[1].contains("first.txt"))
        let firstMerge = prompts[2]
        let earlier = try XCTUnwrap(firstMerge.range(of: "窗口 1 · first.txt"))
        let later = try XCTUnwrap(firstMerge.range(of: "窗口 2 · second.txt"))
        XCTAssertLessThan(earlier.lowerBound, later.lowerBound)
        XCTAssertTrue(firstMerge.contains("星灯が消えた。"))
        XCTAssertTrue(prompts[4].contains("测试作品"))
        XCTAssertTrue(prompts[4].contains("星灯"))
        XCTAssertEqual(requests.compactMap { $0["reasoning_effort"] as? String }, ["low", "low", "high", "low", "high"])
        XCTAssertEqual(requests.compactMap { $0["thinking_token_budget"] as? Int }, [4_000, 4_000, 18_000, 4_000, 18_000])
        XCTAssertTrue(requests.allSatisfy { $0["max_tokens"] == nil && $0["max_completion_tokens"] == nil })
        let exported = SettingsProfileFile(name: "Planner", settings: settings)
        let decoded = try JSONDecoder().decode(SettingsProfileFile.self, from: JSONEncoder().encode(exported))
        XCTAssertEqual(decoded.settings, settings)
    }

    func testParallelPlannerKeepsFirstLockedNameAcrossGlossaryAndCharacters() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport { user in
            guard user.contains("专名译法暂定") else { return nil }
            var guide = plannerTestGuide()
            if user.contains("first.txt") {
                guide.terms = [.init(source: "灯守", target: "守灯人")]
            } else {
                guide.characters = [.init(source: "灯守", target: "灯之卫士")]
            }
            return plannerTestJSON(guide)
        }
        let settings = AppSettings(provider: .vllm, concurrentRequests: 2, pauseAfterOverview: true)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport))
        let sources = [SourceDocument(name: "first.txt", text: "灯守が来た。"), SourceDocument(name: "second.txt", text: "灯守は笑った。")]
        let job = try await pipeline.createOutlineJob(name: "Glossary", sources: sources, series: true, settings: settings)
        let planned = try await pipeline.run(jobID: job.id, settings: settings)
        let guide = try XCTUnwrap(planned.guide)
        let glossary = PromptBuilder.relevantGlossary(in: "灯守", guide: guide)
        XCTAssertEqual(guide.characters.first?.target, "守灯人")
        XCTAssertEqual(guide.terms.first?.target, "守灯人")
        XCTAssertEqual(Set(glossary.map(\.target)), ["守灯人"])
    }

    func testParallelPlannerFoldsConfirmedNicknameWithoutChangingItsLockedTarget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport { user in
            var guide = plannerTestGuide()
            if user.contains("专名译法暂定") {
                guide.characters = user.contains("first.txt")
                    ? [.init(source: "結城遥", target: "结城遥", role: "主角")]
                    : [.init(source: "はる", target: "阿遥", voice: "习惯使用敬语")]
            } else if user.contains("窗口 2 · second.txt") {
                guide.characters = [.init(source: "結城遥", target: "结城遥", aliases: [.init(source: "はる", target: "小遥")])]
            }
            return plannerTestJSON(guide)
        }
        let settings = AppSettings(provider: .vllm, concurrentRequests: 2, pauseAfterOverview: true)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport))
        let sources = [
            SourceDocument(name: "first.txt", text: "結城遥は来た。"),
            SourceDocument(name: "second.txt", text: "はる、と呼んだ。"),
            SourceDocument(name: "third.txt", text: "はるは笑った。")
        ]
        let job = try await pipeline.createOutlineJob(name: "Alias", sources: sources, series: true, settings: settings)
        let planned = try await pipeline.run(jobID: job.id, settings: settings)
        let characters = try XCTUnwrap(planned.guide?.characters)
        XCTAssertEqual(characters.map(\.source), ["結城遥"])
        XCTAssertEqual(characters.first?.aliases.map(\.source), ["はる"])
        XCTAssertEqual(characters.first?.aliases.map(\.target), ["阿遥"])
        XCTAssertEqual(characters.first?.voice, "习惯使用敬语")
    }

    func testCompactPlannerSynthesisRetainsReadingGuidance() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport { user in
            guard user.contains("专名译法暂定") else { return nil }
            var guide = plannerTestGuide()
            guide.style.dialogue = "保留敬称"
            guide.rules[0] = "保留信件格式"
            guide.terms = [.init(source: "星灯", target: "星灯" + String(repeating: "域", count: 4_500))]
            return plannerTestJSON(guide)
        }
        let settings = AppSettings(provider: .vllm, controllerContext: 8_192, concurrentRequests: 2, pauseAfterOverview: true)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport))
        let sources = [SourceDocument(name: "first.txt", text: "星灯を見つけた。"), SourceDocument(name: "second.txt", text: "星灯が消えた。")]
        let job = try await pipeline.createOutlineJob(name: "Compact", sources: sources, series: true, settings: settings)
        let planned = try await pipeline.run(jobID: job.id, settings: settings)
        XCTAssertEqual(planned.status, .awaitingGuide)
        XCTAssertEqual(planned.guide?.synopsis, "一段测试故事。")
        XCTAssertEqual(planned.guide?.style.dialogue, "保留敬称")
        XCTAssertTrue(planned.guide?.rules.contains("保留信件格式") == true)
        XCTAssertFalse(planned.guide?.rules.contains("忠实原文") == true)
    }

    func testPausedParallelOutlineReusesSavedDraftWhenConcurrencyChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let heldRead = AsyncStream.makeStream(of: Void.self)
        let transport = ObservedChatTransport(firstWaveSize: 2) { user in
            if user.contains("专名译法暂定") && user.contains("held.txt") {
                for await _ in heldRead.stream {}
            }
        }
        let settings = AppSettings(provider: .vllm, concurrentRequests: 2, pauseAfterOverview: true)
        let client = LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport)
        let pipeline = TranslationPipeline(store: store, client: client)
        let sources = [SourceDocument(name: "held.txt", text: "Hello."), SourceDocument(name: "saved.txt", text: "Goodbye.")]
        let job = try await pipeline.createOutlineJob(name: "Pause plan", sources: sources, series: true, settings: settings)
        let paused = try await Task {
            try await pipeline.run(jobID: job.id, settings: settings) { event in
                if case .snapshot(_, "大纲初读", let snapshot) = event, snapshot?.windowIndex == 2 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }.value
        XCTAssertEqual(paused.status, .paused)
        let saved = try await store.loadJob(id: job.id)
        XCTAssertEqual(saved?.plannerCheckpoint?.pendingDrafts?.keys.sorted(), [1])
        XCTAssertEqual(saved?.plannerCheckpoint?.completedWindows, [])
        XCTAssertNil(saved?.guide)

        var serial = settings
        serial.concurrentRequests = 1
        let resumeTransport = MockLMStudioTransport()
        let resumeClient = LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: resumeTransport)
        let resumed = try await TranslationPipeline(store: store, client: resumeClient).run(jobID: job.id, settings: serial)
        XCTAssertEqual(resumed.status, .awaitingGuide)
        XCTAssertEqual(resumed.controllerTokens, 80)
        XCTAssertEqual(resumed.plannerCheckpoint?.completedWindows.map(\.fileIndex), [0, 1])
        let resumedPrompts = resumeTransport.recordedRequests.compactMap { request -> String? in
            let body = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            return (body?["messages"] as? [[String: String]])?.last?["content"]
        }
        XCTAssertEqual(resumedPrompts.filter { $0.contains("专名译法暂定") }.count, 1)
        XCTAssertTrue(resumedPrompts.first?.contains("held.txt") == true)
    }

    func testSingleWindowOutlineUsesReadEffortWithoutSynthesis() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport()
        let settings = AppSettings(provider: .glmCodingPlan, concurrentRequests: 16, pauseAfterOverview: true,
                                   plannerReadReasoning: .off, plannerMergeReasoning: .standard)
        let client = LMStudioClient(baseURL: "https://example.test", provider: .glmCodingPlan, transport: transport)
        let pipeline = TranslationPipeline(store: store, client: client)
        let job = try await pipeline.createOutlineJob(name: "Short", sources: [.init(name: "story.txt", text: "Hello.")],
                                               series: false, settings: settings)
        let planned = try await pipeline.run(jobID: job.id, settings: settings)
        XCTAssertEqual(planned.status, .awaitingGuide)
        XCTAssertNil(planned.plannerCheckpoint?.pendingDrafts)
        XCTAssertEqual(transport.recordedRequests.count, 1)
        let request = try XCTUnwrap(transport.recordedRequests.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        XCTAssertEqual((body["thinking"] as? [String: String])?["type"], "disabled")
        XCTAssertNil(body["reasoning_effort"])
        let roundTrip = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(roundTrip.plannerReadReasoning, .off)
        XCTAssertEqual(roundTrip.plannerMergeReasoning, .standard)
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"controllerReasoning":"high"}"#.utf8))
        XCTAssertEqual(legacy.plannerReadReasoning, .standard)
        XCTAssertEqual(legacy.plannerMergeReasoning, .standard)
        XCTAssertEqual(legacy.controllerReasoning, "high")
    }

    func testParallelReviewWaitsForPrecedingRetryBeforeCheckingOverlap() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let settings = AppSettings(provider: .vllm, concurrentRequests: 2, passScore: 95, maxRetries: 0)
        let source = SourceDocument(name: "story.txt", text: "First. Second.")
        let repeated = "沿着河堤走到天亮时她才发现两岸浅浅的积雪已经渐渐消融"
        let old = TranslationAttempt(translation: "旧候选。", review: TranslationReview(verdict: "revise", score: 60))
        let chunks = [
            TranslationChunk(index: 0, fileIndex: 0, fileName: source.name, source: "First.", status: .translated,
                             attempts: [old, TranslationAttempt(translation: repeated)], finalTranslation: old.translation),
            TranslationChunk(index: 1, fileIndex: 0, fileName: source.name, source: "Second.", status: .translated,
                             attempts: [TranslationAttempt(translation: repeated + "。")])
        ]
        var job = TranslationJob(name: "Overlap", series: false, sourceFiles: [source], chunks: chunks)
        job.guide = TranslationGuide(titleZh: "测试", sourceLanguage: "英语")
        try await store.save(job)
        let transport = MockLMStudioTransport()
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport))
        let finished = try await pipeline.run(jobID: job.id, settings: settings)
        XCTAssertEqual(finished.chunks.map(\.status), [.done, .flagged])
        XCTAssertTrue(finished.chunks[1].latestAttempt?.review?.automaticChecks.contains(where: {
            $0.message.contains("上一片段译文末尾重复")
        }) == true)
    }

    func testPausingParallelReviewPreservesCompletedWorkAndResumesUnfinishedReview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let blocked = expectation(description: "second review is still streaming")
        let saved = expectation(description: "first review is committed")
        let transport = ObservedChatTransport { user in
            if user.contains("审校第 2 个片段") {
                blocked.fulfill()
                try await Task.sleep(for: .seconds(20))
            }
        }
        let settings = AppSettings(provider: .vllm, concurrentRequests: 2, maxRetries: 0)
        let source = SourceDocument(name: "story.txt", text: "First. Second.")
        let chunks = ["First.", "Second."].enumerated().map { index, text in
            TranslationChunk(index: index, fileIndex: 0, fileName: source.name, source: text, status: .translated,
                             attempts: [TranslationAttempt(translation: index == 0 ? "第一段。" : "第二段。")])
        }
        var job = TranslationJob(name: "Pause", series: false, sourceFiles: [source], chunks: chunks)
        job.guide = TranslationGuide(titleZh: "测试", sourceLanguage: "英语")
        try await store.save(job)
        let jobID = job.id
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport))
        let run = Task {
            try await pipeline.run(jobID: jobID, settings: settings) { event in
                if case .chunk(_, 0) = event { saved.fulfill() }
            }
        }
        await fulfillment(of: [blocked, saved], timeout: 5)
        run.cancel()
        let paused = try await run.value
        XCTAssertEqual(paused.status, .paused)
        XCTAssertEqual(paused.chunks.map(\.status), [.done, .translated])
        XCTAssertNil(paused.chunks[1].latestAttempt?.review)

        let resumedTransport = MockLMStudioTransport()
        let resumedPipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: resumedTransport))
        let finished = try await resumedPipeline.run(jobID: jobID, settings: settings)
        XCTAssertEqual(finished.status, .completed)
        XCTAssertEqual(finished.chunks.map { $0.attempts.count }, [1, 1])
        XCTAssertEqual(resumedTransport.recordedRequests.count, 1)
    }

    func testPauseDrainsAnAlreadyFinishedConcurrentReview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let releaseSecond = AsyncStream.makeStream(of: Void.self)
        let secondFinished = DispatchSemaphore(value: 0)
        let transport = ObservedChatTransport { user in
            if user.contains("审校第 2 个片段") {
                for await _ in releaseSecond.stream {}
            }
        }
        let settings = AppSettings(provider: .vllm, concurrentRequests: 2)
        let source = SourceDocument(name: "story.txt", text: "First. Second.")
        let chunks = ["First.", "Second."].enumerated().map { index, text in
            TranslationChunk(index: index, fileIndex: 0, fileName: source.name, source: text, status: .translated,
                             attempts: [TranslationAttempt(translation: "译文 \(index)。")])
        }
        var job = TranslationJob(name: "Drain", series: false, sourceFiles: [source], chunks: chunks)
        job.guide = TranslationGuide(titleZh: "测试", sourceLanguage: "英语")
        try await store.save(job)
        let jobID = job.id
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport))
        let run = Task {
            try await pipeline.run(jobID: jobID, settings: settings) { event in
                switch event {
                case .chunk(_, 0):
                    releaseSecond.continuation.finish()
                    // The second child finishes while the parent is still committing the first result.
                    XCTAssertEqual(secondFinished.wait(timeout: .now() + 5), .success)
                    withUnsafeCurrentTask { $0?.cancel() }
                case .streamFinished(_, "审校", 1):
                    secondFinished.signal()
                default:
                    break
                }
            }
        }
        let paused = try await run.value
        XCTAssertEqual(paused.status, .paused)
        XCTAssertEqual(paused.chunks.map(\.status), [.done, .done])
        XCTAssertEqual(paused.controllerTokens, 40)
        let reloaded = try await store.loadJob(id: jobID)
        XCTAssertEqual(reloaded?.chunks.map(\.status), [.done, .done])
    }

    func testConcurrencyDefaultsForOlderProfilesAndClampsImportedSettings() throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(AppSettings.self, from: Data("{}".utf8)).concurrentRequests, 1)
        XCTAssertEqual(try decoder.decode(AppSettings.self, from: Data(#"{"concurrentRequests":-5}"#.utf8)).concurrentRequests, 1)
        XCTAssertEqual(try decoder.decode(AppSettings.self, from: Data(#"{"concurrentRequests":99}"#.utf8)).concurrentRequests, 16)
        let profile = SettingsProfileFile(name: "Parallel", settings: AppSettings(concurrentRequests: 16))
        let data = try JSONEncoder().encode(profile)
        XCTAssertEqual(try decoder.decode(SettingsProfileFile.self, from: data).settings.concurrentRequests, 16)
    }

    func testExplicitRetryGetsFreshInferenceAndRetryBudgetAfterOldHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let revise = #"{"scores":{"accuracy":6,"completeness":6,"terminology":6,"fluency":6,"style":6},"issues":[],"revision_instructions":["重译"],"verdict":"revise","comment":"继续修订。"}"#
        let pass = #"{"scores":{"accuracy":8,"completeness":8,"terminology":8,"fluency":8,"style":8},"issues":[],"revision_instructions":[],"verdict":"pass","comment":"通过。"}"#
        let transport = MockLMStudioTransport(chatResponses: ["新译文1。", revise, "新译文2。", pass])
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", passScore: 70, maxRetries: 1, pauseAfterOverview: false)
        let attempts = (0..<3).map { _ -> TranslationAttempt in
            var attempt = TranslationAttempt(translation: "历史译文", temperature: 0.3)
            attempt.review = TranslationReview(verdict: "pass", comment: "旧评审", score: 100)
            return attempt
        }
        var chunk = TranslationChunk(index: 0, fileIndex: 0, fileName: "story.txt", source: "Hello there.", status: .done, attempts: attempts, finalTranslation: "历史译文", reviewScore: 100)
        chunk.explicitRetryPending = nil
        var job = TranslationJob(name: "Retry history", series: false, sourceFiles: [SourceDocument(name: "story.txt", text: "Hello there.")], chunks: [chunk])
        job.guide = TranslationGuide(titleZh: "测试作品", sourceLanguage: "英语")
        job.status = .completed
        try await store.save(job)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))

        let queued = try await pipeline.retranslate(jobID: job.id, chunkIndex: 0, note: "再次翻译")
        XCTAssertEqual(queued.chunks[0].explicitRetryPending, true)
        XCTAssertEqual(queued.chunks[0].retryCycleStartIndex, 3)
        let finished = try await pipeline.run(jobID: job.id, settings: settings)
        XCTAssertEqual(finished.chunks[0].attempts.count, 5)
        XCTAssertEqual(finished.chunks[0].finalTranslation, "新译文2。")
        XCTAssertNil(finished.chunks[0].explicitRetryPending)
        let translatorCalls = transport.recordedRequests.filter { request in
            guard request.url?.path == "/v1/chat/completions",
                  let body = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any] else { return false }
            return body["model"] as? String == "translator"
        }
        XCTAssertEqual(translatorCalls.count, 2)
    }

    func testOriginalRetryBudgetDoesNotResetAfterResume() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let revise = #"{"scores":{"accuracy":6,"completeness":6,"terminology":6,"fluency":6,"style":6},"issues":[],"revision_instructions":["修订"],"verdict":"revise","comment":"继续修订。"}"#
        let transport = MockLMStudioTransport(chatResponses: ["新译文。", revise])
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", passScore: 70, maxRetries: 2, pauseAfterOverview: false)
        let attempts = (0..<2).map { _ -> TranslationAttempt in
            var attempt = TranslationAttempt(translation: "旧译文。", temperature: 0.5)
            attempt.review = TranslationReview(verdict: "revise", comment: "需修改", score: 60)
            return attempt
        }
        let chunk = TranslationChunk(index: 0, fileIndex: 0, fileName: "story.txt", source: "Hello there.", status: .scouted, attempts: attempts)
        var job = TranslationJob(name: "Resume retry budget", series: false, sourceFiles: [SourceDocument(name: "story.txt", text: "Hello there.")], chunks: [chunk])
        job.guide = TranslationGuide(titleZh: "测试作品", sourceLanguage: "英语")
        job.status = .paused
        try await store.save(job)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))

        let resumed = try await pipeline.run(jobID: job.id, settings: settings)
        XCTAssertEqual(resumed.chunks[0].retryCycleStartIndex, nil)
        XCTAssertEqual(resumed.chunks[0].attempts.count, 3)
        XCTAssertEqual(resumed.chunks[0].status, .flagged)
        let translatorBodies = transport.recordedRequests.filter { $0.url?.path == "/v1/chat/completions" }.compactMap { request in
            try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        }.filter { $0["model"] as? String == "translator" }
        XCTAssertEqual(translatorBodies.count, 1)
    }

    func testExplicitRetryResumeUsesCycleRelativeTemperatureAndFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let source = String(repeating: "Original passage. ", count: 180)
        var attempts = (0..<3).map { _ -> TranslationAttempt in
            var attempt = TranslationAttempt(translation: "历史译文。", temperature: 0.5)
            attempt.review = TranslationReview(verdict: "pass", comment: "旧周期通过", score: 100)
            return attempt
        }
        var currentCycleAttempt = TranslationAttempt(translation: "待修订译文。", temperature: 0.5)
        currentCycleAttempt.review = TranslationReview(verdict: "revise", comment: "存在硬伤", automaticChecks: [QualityFinding(message: "截断", hard: true)], score: 60)
        attempts.append(currentCycleAttempt)
        let chunk = TranslationChunk(index: 0, fileIndex: 0, fileName: "story.txt", source: source, status: .scouted, attempts: attempts, retryCycleStartIndex: 3)
        var job = TranslationJob(name: "Resume explicit retry", series: false, sourceFiles: [SourceDocument(name: "story.txt", text: source)], chunks: [chunk])
        job.guide = TranslationGuide(titleZh: "测试作品", sourceLanguage: "英语")
        job.status = .paused
        try await store.save(job)
        let transport = MockLMStudioTransport()
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", maxRetries: 1, pauseAfterOverview: false)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))

        let resumed = try await pipeline.run(jobID: job.id, settings: settings)
        let translatorBodies = transport.recordedRequests.filter { $0.url?.path == "/v1/chat/completions" }.compactMap { request in
            try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        }.filter { $0["model"] as? String == "translator" }
        XCTAssertEqual(resumed.chunks[0].retryCycleStartIndex, 3)
        XCTAssertEqual(resumed.chunks[0].attempts.count, 5)
        XCTAssertEqual(resumed.chunks[0].attempts.last?.temperature, settings.translatorTemperature)
        XCTAssertEqual(translatorBodies.count, 1)
        XCTAssertEqual(translatorBodies.first?["temperature"] as? Double, settings.translatorTemperature)
    }

    func testReviewerCancellationPausesWithoutFallbackReviewOrJSONRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport(cancelChatWhenUserContains: "审校第")
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", pauseAfterOverview: false)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))
        let job = try await pipeline.createOutlineJob(name: "Cancel", sources: [SourceDocument(name: "story.txt", text: "Hello there.")], series: false, settings: settings)

        let paused = try await pipeline.run(jobID: job.id, settings: settings)
        XCTAssertEqual(paused.status, .paused)
        XCTAssertNil(paused.chunks[0].latestAttempt?.review)
        XCTAssertEqual(transport.recordedRequests.filter { $0.url?.path == "/v1/chat/completions" }.count, 4)
    }

    func testMemoryCompressionCancellationDoesNotUseTruncatedFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport(cancelChatWhenUserContains: "以下记忆有", longScoutMemory: true)
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", pauseAfterOverview: false)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))
        let job = try await pipeline.createOutlineJob(name: "Cancel compression", sources: [SourceDocument(name: "story.txt", text: "Hello there.")], series: false, settings: settings)

        let paused = try await pipeline.run(jobID: job.id, settings: settings)
        XCTAssertEqual(paused.status, .paused)
        XCTAssertTrue(paused.chunks[0].attempts.isEmpty)
        XCTAssertEqual(transport.recordedRequests.filter { $0.url?.path == "/v1/chat/completions" }.count, 3)
    }

    func testSwapUnloadsOnlyConfiguredCounterpartInstances() async throws {
        let transport = MockLMStudioTransport(initiallyLoaded: [
            "controller": ("instance-controller", 32_768),
            "translator": ("instance-translator", 32_768),
            "unrelated-model": ("instance-unrelated", 32_768)
        ])
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", modelStrategy: .swap)
        try await ModelScheduler.prepare(role: "controller", settings: settings, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))
        let unloadIDs = transport.recordedRequests.filter { $0.url?.path == "/api/v1/models/unload" }.compactMap { request in
            (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: String]
        }.compactMap { $0["instance_id"] }
        XCTAssertEqual(unloadIDs, ["instance-translator"])
    }

    func testSwapKeepsLoadedModelWhenControllerAndTranslatorAreSame() async throws {
        let transport = MockLMStudioTransport(initiallyLoaded: ["controller": ("instance-controller", 65_536)])
        let settings = AppSettings(controllerModel: "controller", translatorModel: "controller", modelStrategy: .swap)
        try await ModelScheduler.prepare(role: "controller", settings: settings, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))
        XCTAssertEqual(transport.recordedRequests.map { $0.url?.path }, ["/api/v1/models"])
    }
}

final class PlannerProviderSecurityAndDiaryTests: XCTestCase {
    func testPlannerRefinesCompleteSourceAcrossBudgetedWindows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let sourceText = String(repeating: "夢を見る。", count: 900)
        var settings = AppSettings(controllerModel: "controller", translatorModel: "translator", controllerContext: 4_096, maxChunkCharacters: 12_000, pauseAfterOverview: true)
        settings.overviewMaxWindows = 1
        let transport = MockLMStudioTransport()
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))
        let job = try await pipeline.createOutlineJob(name: "Budgeted", sources: [SourceDocument(name: "long.txt", text: sourceText)], series: false, settings: settings)
        let planned = try await pipeline.run(jobID: job.id, settings: settings)
        let checkpoint = try XCTUnwrap(planned.plannerCheckpoint)
        XCTAssertGreaterThan(checkpoint.completedWindows.count, 1)
        XCTAssertEqual(checkpoint.completedWindows.first?.startOffset, 0)
        XCTAssertEqual(checkpoint.completedWindows.last?.endOffset, sourceText.count)
        for pair in zip(checkpoint.completedWindows, checkpoint.completedWindows.dropFirst()) {
            XCTAssertEqual(pair.0.endOffset, pair.1.startOffset)
        }
        XCTAssertEqual(checkpoint.mergedGuide.titleZh, "测试作品")
        let chatRequestCount = transport.recordedRequests.filter { $0.url?.path == "/v1/chat/completions" }.count
        XCTAssertEqual(chatRequestCount, checkpoint.completedWindows.count)

        let firstCompletedWindow = try XCTUnwrap(checkpoint.completedWindows.first)
        var interruptedJob = planned
        interruptedJob.guide = nil
        interruptedJob.status = .paused
        interruptedJob.plannerCheckpoint = PlannerCheckpoint(
            sourceDigest: checkpoint.sourceDigest,
            configurationDigest: checkpoint.configurationDigest,
            nextFileIndex: firstCompletedWindow.fileIndex,
            nextOffset: firstCompletedWindow.endOffset,
            mergedGuide: checkpoint.mergedGuide,
            completedWindows: [firstCompletedWindow]
        )
        try await store.save(interruptedJob)
        let resumed = try await pipeline.run(jobID: job.id, settings: settings)
        let resumedCheckpoint = try XCTUnwrap(resumed.plannerCheckpoint)
        XCTAssertEqual(resumedCheckpoint.completedWindows.count, checkpoint.completedWindows.count)
        XCTAssertEqual(resumedCheckpoint.completedWindows.first?.id, firstCompletedWindow.id)
        XCTAssertEqual(transport.recordedRequests.filter { $0.url?.path == "/v1/chat/completions" }.count - chatRequestCount, checkpoint.completedWindows.count - 1)
    }

    func testPlannerShrinksWindowForDenseSectionHeadingsWithoutDroppingSections() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceText = (1...40).map { index in "第\(index)章" + String(repeating: "題", count: 60) + "\n本文\(index)。\n" }.joined()
        var settings = AppSettings(controllerModel: "controller", translatorModel: "translator", controllerContext: 4_096, maxChunkCharacters: 12_000, pauseAfterOverview: true)
        settings.overviewMaxWindows = 1
        let pipeline = TranslationPipeline(store: JobStore(rootURL: root), client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: MockLMStudioTransport()))
        let job = try await pipeline.createOutlineJob(name: "Dense sections", sources: [SourceDocument(name: "dense.txt", text: sourceText)], series: false, settings: settings)
        let planned = try await pipeline.run(jobID: job.id, settings: settings)
        let checkpoint = try XCTUnwrap(planned.plannerCheckpoint)
        XCTAssertGreaterThan(checkpoint.completedWindows.count, 1)
        XCTAssertEqual(checkpoint.completedWindows.first?.startOffset, 0)
        XCTAssertEqual(checkpoint.completedWindows.last?.endOffset, sourceText.count)
        for pair in zip(checkpoint.completedWindows, checkpoint.completedWindows.dropFirst()) {
            XCTAssertEqual(pair.0.endOffset, pair.1.startOffset)
        }
        XCTAssertEqual(Set(checkpoint.completedWindows.flatMap(\.sectionIDs)), Set((planned.sections ?? []).map(\.id)))
    }

    func testRefineMergesLaterSectionAndCharacterEvidenceWithoutChangingLockedNames() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = MockLMStudioTransport()
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", controllerContext: 4_096, maxChunkCharacters: 30_000, contextCharacters: 0, pauseAfterOverview: true)
        let source = "第一夜\n" + String(repeating: "主人公は歩く。主人公様は止まる。龍王を思い出す。\n", count: 1_000)
        let store = JobStore(rootURL: root)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))
        let job = try await pipeline.createOutlineJob(name: "夢十夜", sources: [SourceDocument(name: "夢十夜.txt", text: source)], series: false, settings: settings)
        let sectionID = try XCTUnwrap(job.sections?.first?.id)
        let first = TranslationGuide(
            titleZh: "锁定标题",
            sourceLanguage: "日语",
            genre: "小说",
            synopsis: "第一窗口情节",
            style: TranslationStyle(narration: "克制叙述", tone: "平静", diction: "简洁", dialogue: "自然", punctuation: "中文标点"),
            characters: [CharacterEntry(source: "主人公", target: "甲", role: "最初身份", voice: "谨慎")],
            terms: [GlossaryEntry(source: "龍王", target: "龙王", category: "人名", note: "初次提及")],
            rules: ["保留第一人称", "忠实原文", "术语一致"],
            sections: [SectionInsight(sectionID: sectionID, sourceTitle: "第一夜", sectionType: "独立小篇", summary: "主人公开始行动。", evidence: "主人公は歩く。")]
        )
        let later = TranslationGuide(
            titleZh: "后续标题",
            sourceLanguage: "日语",
            genre: "小说",
            synopsis: "第二窗口线索",
            style: TranslationStyle(narration: "保留内心距离", tone: "克制", diction: "自然", dialogue: "口语", punctuation: "中文标点"),
            characters: [CharacterEntry(source: "主人公", target: "乙", gender: "男", role: "真实身份", voice: "坚定", aliases: [GlossaryAlias(source: "主人公様", target: "主人公大人")])],
            terms: [GlossaryEntry(source: "龍王", target: "王龙", category: "人名", note: "后续再次出现")],
            rules: ["保持敬称一致", "忠实原文", "术语一致"],
            sections: [SectionInsight(sectionID: sectionID, sourceTitle: "第一夜", sectionType: "人物线索", summary: "主人公遇到阻碍。", evidence: "主人公様は止まる。")]
        )
        let encoder = JSONEncoder()
        transport.enqueueChatResponses([
            String(decoding: try encoder.encode(first), as: UTF8.self),
            String(decoding: try encoder.encode(later), as: UTF8.self)
        ])

        let refined = try await pipeline.run(jobID: job.id, settings: settings)
        let guide = try XCTUnwrap(refined.guide)
        let character = try XCTUnwrap(guide.characters.first { $0.source == "主人公" })
        let term = try XCTUnwrap(guide.terms.first { $0.source == "龍王" })
        let section = try XCTUnwrap(guide.sections.first { $0.sectionID == sectionID })
        XCTAssertGreaterThan(try XCTUnwrap(refined.plannerCheckpoint).completedWindows.count, 1)
        XCTAssertEqual(guide.titleZh, "锁定标题")
        XCTAssertTrue(guide.synopsis.contains("第一窗口情节"))
        XCTAssertTrue(guide.synopsis.contains("第二窗口线索"))
        XCTAssertTrue(guide.rules.contains("保留第一人称"))
        XCTAssertTrue(guide.rules.contains("保持敬称一致"))
        XCTAssertEqual(character.target, "甲")
        XCTAssertEqual(character.gender, "男")
        XCTAssertTrue(character.role.contains("最初身份"))
        XCTAssertTrue(character.role.contains("真实身份"))
        XCTAssertTrue(character.voice.contains("谨慎"))
        XCTAssertTrue(character.voice.contains("坚定"))
        XCTAssertTrue(character.aliases.contains { $0.source == "主人公様" && $0.target == "主人公大人" })
        XCTAssertEqual(term.target, "龙王")
        XCTAssertTrue(term.note.contains("初次提及"))
        XCTAssertTrue(term.note.contains("后续再次出现"))
        XCTAssertTrue(section.summary.contains("主人公开始行动。"))
        XCTAssertTrue(section.summary.contains("主人公遇到阻碍。"))
        XCTAssertTrue(section.evidence.contains("主人公は歩く。"))
        XCTAssertTrue(section.evidence.contains("主人公様は止まる。"))
    }

    func testOversizedAccumulatedGuideFailsWithoutDroppingEarlierFacts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport()
        let settings = AppSettings(controllerModel: "controller", controllerContext: 8_192, maxChunkCharacters: 120_000, contextCharacters: 0)
        let names = (0..<240).map { String(format: "T%03d", $0) }
        let source = names.joined(separator: " ") + "\n" + String(repeating: "主人公继续前进。", count: 15_000)
        let terms = names.map { GlossaryEntry(source: $0, target: "译\($0)" + String(repeating: "名", count: 40)) }
        let guide = TranslationGuide(
            titleZh: "保留所有事实",
            sourceLanguage: "日语",
            genre: "小说",
            synopsis: "主人公继续前进。",
            style: TranslationStyle(narration: "叙述稳定", tone: "平实", diction: "自然", dialogue: "口语", punctuation: "中文标点"),
            terms: terms,
            rules: ["忠实原文", "术语一致", "保留段落"]
        )
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))
        let job = try await pipeline.createOutlineJob(name: "Long guide", sources: [SourceDocument(name: "long.txt", text: source)], series: false, settings: settings)
        transport.enqueueChatResponses([String(decoding: try JSONEncoder().encode(guide), as: UTF8.self)])
        do {
            _ = try await pipeline.run(jobID: job.id, settings: settings)
            XCTFail("Expected an explicit context-budget failure")
        } catch TranslationPipelineError.plannerContextExceeded {
        } catch {
            XCTFail("Unexpected error type")
        }
        let loadedJob = try await store.loadJob(id: job.id)
        let saved = try XCTUnwrap(loadedJob)
        let checkpoint = try XCTUnwrap(saved.plannerCheckpoint)
        XCTAssertEqual(checkpoint.completedWindows.count, 1)
        XCTAssertEqual(checkpoint.mergedGuide.terms.count, terms.count)
        XCTAssertEqual(checkpoint.mergedGuide.terms.map(\.source), names)
        XCTAssertEqual(transport.recordedRequests.filter { $0.url?.path == "/v1/chat/completions" }.count, 1)
    }

    func testPersistedTranslatingChunkIsRecoveredOnResume() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator", pauseAfterOverview: true)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: MockLMStudioTransport()))
        var job = try await pipeline.createOutlineJob(name: "Resume", sources: [SourceDocument(name: "resume.txt", text: "一段用于恢复测试的原文。")], series: false, settings: settings)
        job.status = .failed
        job.error = "previous empty model completion"
        job.chunks[0].status = .translating
        try await store.save(job)

        let resumed = try await pipeline.run(jobID: job.id, settings: settings)
        XCTAssertEqual(resumed.status, .awaitingGuide)
        XCTAssertNotEqual(resumed.chunks[0].status, .translating)
    }

    func testGuideAndManualTranslationEditsNeedNoModelRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport()
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: "not a url", provider: .glmCodingPlan, transport: transport))
        let source = String(repeating: "The narrator describes a quiet afternoon in the old house. ", count: 4) + "The quoted word 「ありがとう」 appears once."
        var job = try await pipeline.createOutlineJob(name: "Offline edits", sources: [SourceDocument(name: "story.txt", text: source)], series: false, settings: AppSettings())
        let historicalReview = TranslationReview(
            scores: ReviewScores(accuracy: 9, completeness: 9, terminology: 8, fluency: 9, style: 9),
            verdict: "pass",
            comment: "历史模型评审",
            score: 90,
            modelReviewed: true
        )
        job.chunks[0].attempts = [TranslationAttempt(translation: "先前译文", review: historicalReview)]
        job.chunks[0].finalTranslation = "先前译文"
        job.chunks[0].reviewScore = historicalReview.score
        try await store.save(job)
        let guideUpdated = try await pipeline.updateGuide(jobID: job.id, guide: TranslationGuide(titleZh: "梦十夜"))
        XCTAssertEqual(guideUpdated.guide?.sourceLanguage, "")
        let editedTranslation = "【源文】这段中文译文保留日语引语「ありがとう」，并按顺序描写人物走进旧屋、看见雨停、回忆往事与周围安静的气氛。"
        let edited = try await pipeline.editTranslation(
            jobID: job.id,
            chunkIndex: 0,
            translation: editedTranslation,
            settings: AppSettings(sourceLanguage: "English", targetLanguage: "简体中文")
        )

        XCTAssertEqual(edited.chunks[0].finalTranslation, editedTranslation)
        XCTAssertNil(edited.chunks[0].reviewScore)
        XCTAssertEqual(edited.chunks[0].attempts.count, 2)
        XCTAssertEqual(edited.chunks[0].attempts[0].review, historicalReview)
        let manualAttempt = try XCTUnwrap(edited.chunks[0].attempts.last)
        XCTAssertEqual(manualAttempt.origin, .manualEdit)
        XCTAssertTrue(manualAttempt.isManualEdit)
        XCTAssertNil(manualAttempt.review)
        XCTAssertTrue(manualAttempt.automaticChecks?.contains { $0.message == "译文含有提示词泄漏" } == true)
        XCTAssertFalse(manualAttempt.automaticChecks?.contains { $0.message.contains("残留原文字符比例") } == true)
        let legacyManualAttempt = TranslationAttempt(translation: "旧编辑", review: TranslationReview(comment: "手动编辑", score: 100, modelReviewed: false), origin: nil)
        XCTAssertTrue(legacyManualAttempt.isManualEdit)
        let modelAttemptWithManualComment = TranslationAttempt(translation: "模型译文", review: TranslationReview(comment: "手动编辑", score: 90, modelReviewed: true), origin: .model)
        XCTAssertFalse(modelAttemptWithManualComment.isManualEdit)
        XCTAssertTrue(transport.recordedRequests.isEmpty)
    }

    func testSettingsOmitLegacyTokenAndRemainBackwardCompatible() throws {
        let legacy = Data(#"{"apiToken":"legacy-only-token","controllerModel":"old-controller"}"#.utf8)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: legacy)
        XCTAssertEqual(decoded.apiToken, "legacy-only-token")
        XCTAssertEqual(decoded.controllerModel, "old-controller")
        XCTAssertEqual(decoded.modelMode, .dual)
        let encoded = try JSONEncoder().encode(decoded)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(object["apiToken"])
    }

    func testNamedSettingsRoundTripAndImportedTokenIsDiscarded() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let legacy = AppSettings(controllerModel: "previous-planner", targetLanguage: "English")
        try await store.saveSettings(legacy)
        let original = try await store.loadSettings()
        var saved = SettingsProfiles(original: original)
        let imported = Data(#"{"name":"远程","settings":{"provider":"vllm","modelMode":"single","controllerModel":"a/model","baseURL":"https://vllm.example.test/v1","apiToken":"must-not-travel","systemPrompts":{"translator":"Translate with care."}}}"#.utf8)
        let profileFile = try JSONDecoder().decode(SettingsProfileFile.self, from: imported)
        XCTAssertEqual(profileFile.settings.apiToken, "")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(profileFile), as: UTF8.self).contains("apiToken"))
        let added = try saved.add(profileFile)
        try await store.saveSettingsProfiles(saved)

        let loaded = try await JobStore(rootURL: root).loadSettingsProfiles()
        var reopened = try XCTUnwrap(loaded)
        XCTAssertEqual(reopened.active.id, added.id)
        XCTAssertEqual(reopened.active.credentialScope, added.id)
        XCTAssertEqual(reopened.active.file.settings.modelMode, .single)
        XCTAssertEqual(reopened.active.file.settings.systemPrompt(for: .translator), "Translate with care.")
        var customized = reopened.active.file.settings
        customized.setSystemPrompt("   ", for: .translator)
        XCTAssertEqual(customized.systemPrompt(for: .translator), SystemPromptRole.translator.defaultText)
        reopened.select(SettingsProfile.originalID)
        XCTAssertNil(reopened.active.credentialScope)
        XCTAssertEqual(reopened.active.file.settings, legacy)
        reopened.select(added.id)
        _ = try reopened.removeActive()
        XCTAssertEqual(reopened.active.id, SettingsProfile.originalID)
    }

    func testChapterSortUsesNaturalNamesAndStableDatesAndPreservesManualOrder() {
        func url(_ name: String) -> URL { URL(fileURLWithPath: "/untitled/\(name)") }
        let newest = Date(timeIntervalSince1970: 100)
        let oldest = Date(timeIntervalSince1970: 10)
        var order = ChapterImportOrder()
        order.append([url("10.txt"), url("2.txt"), url("1.txt"), url("2.txt"), url("cover.jpg")]) {
            ["10.txt": oldest, "2.txt": newest][$0.lastPathComponent]
        }
        XCTAssertEqual(order.chapters.map { $0.url.lastPathComponent }, ["1.txt", "2.txt", "10.txt"])
        order.apply(.nameDescending)
        XCTAssertEqual(order.chapters.map { $0.url.lastPathComponent }, ["10.txt", "2.txt", "1.txt"])
        order.apply(.newestFirst)
        XCTAssertEqual(order.chapters.map { $0.url.lastPathComponent }, ["2.txt", "10.txt", "1.txt"])
        order.apply(.oldestFirst)
        XCTAssertEqual(order.chapters.map { $0.url.lastPathComponent }, ["10.txt", "2.txt", "1.txt"])
        order.apply(.arrival)
        XCTAssertEqual(order.chapters.map { $0.url.lastPathComponent }, ["10.txt", "2.txt", "1.txt"])
        XCTAssertTrue(order.move(order.chapters[0].id, to: order.chapters[2].id))
        order.append([url("3.txt")]) { _ in oldest }
        XCTAssertNil(order.sort)
        XCTAssertEqual(order.chapters.map { $0.url.lastPathComponent }, ["2.txt", "1.txt", "10.txt", "3.txt"])
    }

    func testPlannerUsesMinimalStructuredSchemaAndCleanDownstreamPrompts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let minimalGuideJSON = #"{"title_zh":"星夜物语","style":{"tone":"第一人称轻小说，口语自然","dialogue":"保留日文轻小说对话引号"},"characters":[{"source":"結城遥","target":"结城遥","gender":"女","voice":"语气温和偏敬语","aliases":[{"source":"遥","target":"遥"}]}],"terms":[{"source":"星灯会","target":"星灯会"}],"rules":["专名与称呼保持前后一致"]}"#
        let minimalMergeJSON = #"{"title_zh":"星夜物语","style":{"tone":"第一人称轻小说，口语自然","dialogue":"保留日文轻小说对话引号"},"characters":[],"rules":["专名与称呼保持前后一致"]}"#
        let transport = MockLMStudioTransport { user in
            if user.contains("通读当前原文窗口") { return minimalGuideJSON }
            if user.contains("按原文顺序合并大纲") { return minimalMergeJSON }
            return nil
        }
        let settings = AppSettings(provider: .vllm, controllerModel: "controller", translatorModel: "translator",
                                   concurrentRequests: 2, pauseAfterOverview: false)
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport))
        let sources = [
            SourceDocument(name: "ch1.txt", text: "結城遥は星灯会へ向かった。"),
            SourceDocument(name: "ch2.txt", text: "遥は静かにうなずいた。")
        ]
        let job = try await pipeline.createOutlineJob(name: "Minimal", sources: sources, series: true, settings: settings)
        let finished = try await pipeline.run(jobID: job.id, settings: settings)
        let guide = try XCTUnwrap(finished.guide)
        XCTAssertEqual(finished.status, .completed)
        XCTAssertEqual(guide.titleZh, "星夜物语")
        XCTAssertEqual(guide.sourceLanguage, "日语")
        XCTAssertEqual(guide.genre, settings.genre)
        XCTAssertTrue(guide.synopsis.isEmpty)
        XCTAssertTrue(guide.sections.isEmpty)
        XCTAssertEqual(guide.rules, ["专名与称呼保持前后一致"])

        let requestBodies = transport.recordedRequests.compactMap { request in
            try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        }
        let readSchema = try XCTUnwrap(requestBodies.compactMap { body -> [String: Any]? in
            guard let format = body["response_format"] as? [String: Any],
                  let jsonSchema = format["json_schema"] as? [String: Any],
                  jsonSchema["name"] as? String == "translation_guide" else { return nil }
            return jsonSchema["schema"] as? [String: Any]
        }.first)
        XCTAssertEqual(Set(readSchema["required"] as? [String] ?? []), ["title_zh", "style", "characters", "terms", "rules"])
        let readProps = try XCTUnwrap(readSchema["properties"] as? [String: Any])
        for removed in ["sections", "synopsis", "source_language", "genre"] {
            XCTAssertNil(readProps[removed])
        }
        let styleSchema = try XCTUnwrap(readProps["style"] as? [String: Any])
        XCTAssertEqual(Set(styleSchema["required"] as? [String] ?? []), ["tone", "dialogue"])
        let termItems = try XCTUnwrap((readProps["terms"] as? [String: Any])?["items"] as? [String: Any])
        XCTAssertEqual(Set(termItems["required"] as? [String] ?? []), ["source", "target"])

        let mergeSchema = try XCTUnwrap(requestBodies.compactMap { body -> [String: Any]? in
            guard let format = body["response_format"] as? [String: Any],
                  let jsonSchema = format["json_schema"] as? [String: Any],
                  jsonSchema["name"] as? String == "translation_guide_merge" else { return nil }
            return jsonSchema["schema"] as? [String: Any]
        }.first)
        XCTAssertEqual(Set(mergeSchema["required"] as? [String] ?? []), ["title_zh", "style", "characters", "rules"])

        let translatorPrompt = PromptBuilder.translator(chunk: finished.chunks[0], previousTranslation: "", guide: guide, settings: settings, revisionInstructions: [])
        XCTAssertFalse(translatorPrompt.user.contains("；；"))
        XCTAssertFalse(translatorPrompt.user.contains("——；"))
        XCTAssertTrue(translatorPrompt.user.contains("结城遥（女）——语气温和偏敬语"))

        let reviewerPrompt = PromptBuilder.reviewer(chunk: finished.chunks[0], translation: "结城遥前往星灯会。", guide: guide, settings: settings, qualityFindings: [])
        XCTAssertFalse(reviewerPrompt.user.contains("叙述：；"))
        XCTAssertFalse(reviewerPrompt.user.contains("：；"))

        var edited = finished
        edited.guide?.terms.append(GlossaryEntry(source: "王都", target: "王都", category: "地名"))
        try await store.save(edited)
        let markdown = try String(contentsOf: root.appendingPathComponent("jobs/\(edited.id.uuidString)/guide.md"), encoding: .utf8)
        XCTAssertTrue(markdown.contains("- 星灯会 → 星灯会\n"))
        XCTAssertTrue(markdown.contains("- 王都 → 王都（地名）"))
    }

    func testResumedParallelOutlineDiscardsMismatchedWindowBoundaries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let settings = AppSettings(provider: .vllm, controllerModel: "controller", translatorModel: "translator",
                                   controllerContext: 4_096, concurrentRequests: 2, pauseAfterOverview: true)
        let source = SourceDocument(name: "novel.txt", text: "冒頭の文。" + String(repeating: "物語が続く。", count: 500) + "末尾の文。")
        let transport = MockLMStudioTransport()
        let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport))
        let job = try await pipeline.createOutlineJob(name: "Stale boundary", sources: [source], series: false, settings: settings)
        let firstRun = try await pipeline.run(jobID: job.id, settings: settings)
        let validCheckpoint = try XCTUnwrap(firstRun.plannerCheckpoint)
        XCTAssertGreaterThan(validCheckpoint.completedWindows.count, 1)

        var staleJob = job
        let staleEvidence = PlannerWindowEvidence(
            id: "0:0-10", fileIndex: 0, fileName: source.name, startOffset: 0, endOffset: 10, sectionIDs: [], sourceDigest: "stale"
        )
        staleJob.plannerCheckpoint = PlannerCheckpoint(
            sourceDigest: validCheckpoint.sourceDigest,
            configurationDigest: validCheckpoint.configurationDigest,
            nextFileIndex: 0, nextOffset: 10,
            mergedGuide: TranslationGuide(titleZh: "旧大纲"),
            completedWindows: [staleEvidence],
            pendingDrafts: [:]
        )
        try await store.save(staleJob)

        let resumed = try await pipeline.run(jobID: job.id, settings: settings)
        let checkpoint = try XCTUnwrap(resumed.plannerCheckpoint)
        XCTAssertEqual(checkpoint.completedWindows.first?.startOffset, 0)
        XCTAssertEqual(checkpoint.completedWindows.last?.endOffset, source.text.count)
        for pair in zip(checkpoint.completedWindows, checkpoint.completedWindows.dropFirst()) {
            XCTAssertEqual(pair.0.endOffset, pair.1.startOffset)
        }
    }

    func testMixedScriptEnglishSourceRespectsLanguageSettingAndAutoDetection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let minimalGuideJSON = #"{"title_zh":"异乡旅人","style":{"tone":"平实自然","dialogue":"自然口语"},"characters":[],"terms":[],"rules":["忠实原文"]}"#
        let sourceText = String(repeating: "She walked down the quiet street thinking about home. ", count: 8) + "Someone whispered 「ありがとう」 in the dark."
        for configured in ["auto", "英语"] {
            let transport = MockLMStudioTransport { user in
                user.contains("通读原文") ? minimalGuideJSON : nil
            }
            let settings = AppSettings(provider: .vllm, controllerModel: "controller", translatorModel: "translator",
                                       pauseAfterOverview: true, sourceLanguage: configured)
            let pipeline = TranslationPipeline(store: store, client: LMStudioClient(baseURL: settings.baseURL, provider: .vllm, transport: transport))
            let job = try await pipeline.createOutlineJob(name: "Mixed-(configured)", sources: [SourceDocument(name: "en.txt", text: sourceText)], series: false, settings: settings)
            let planned = try await pipeline.run(jobID: job.id, settings: settings)
            XCTAssertEqual(planned.guide?.sourceLanguage, "英语")
        }
    }

    func testSectionInsightUsesDocumentedJSONFieldNames() throws {
        let value = SectionInsight(sectionID: "file-0-section-1", sourceTitle: "第一夜", sectionType: "独立篇章", summary: "夜间故事。", evidence: "第一夜")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: String])
        XCTAssertEqual(object["section_id"], "file-0-section-1")
        XCTAssertEqual(object["source_title"], "第一夜")
        XCTAssertEqual(object["section_type"], "独立篇章")
        XCTAssertNil(object["sectionID"])
    }

    func testGLMCodingPlanUsesProviderPrefixAndSafeRequestFields() async throws {
        let transport = MockLMStudioTransport()
        let client = LMStudioClient(baseURL: "https://open.bigmodel.cn/api/coding/paas/v4", apiToken: "test-key", provider: .glmCodingPlan, transport: transport)
        _ = try await client.chat(model: "glm-5.3-flash", prompt: ChatPrompt(system: "system", user: "hello"), temperature: 1, maxTokens: 64, contextLength: 4_096, reasoningEffort: "none", responseSchema: ["type": "object"])
        let request = try XCTUnwrap(transport.recordedRequests.first)
        XCTAssertEqual(request.url?.path, "/api/coding/paas/v4/chat/completions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        XCTAssertEqual(body["temperature"] as? Double, 1)
        XCTAssertEqual((body["thinking"] as? [String: String])?["type"], "enabled")
        XCTAssertNil(body["reasoning_effort"])
        XCTAssertNil(body["top_p"])
        XCTAssertNil(body["stream_options"])
        XCTAssertEqual((body["response_format"] as? [String: String])?["type"], "json_object")

        let settings = AppSettings(provider: .glmCodingPlan)
        try await ModelScheduler.prepare(role: "controller", settings: settings, client: client)
        XCTAssertEqual(transport.recordedRequests.count, 1)
    }

    func testGLMTranslationBudgetIncludesThinkingReserve() {
        let source = String(repeating: "夏目漱石の小説。", count: 100)
        let localBudget = TranslationOutputBudget.maxTokens(source: source, provider: .lmStudio)
        let glmBudget = TranslationOutputBudget.maxTokens(source: source, provider: .glmCodingPlan)
        XCTAssertEqual(glmBudget - localBudget, max(12_288, localBudget))
        XCTAssertGreaterThan(glmBudget, localBudget)
    }

    func testEmptyPlannerCompletionIsDiagnosticAndNotRetriedUnchanged() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = MockLMStudioTransport(chatResponses: [""], chatFinishReasons: ["length"])
        let pipeline = TranslationPipeline(store: JobStore(rootURL: root), client: LMStudioClient(baseURL: "http://127.0.0.1:1234", transport: transport))
        let settings = AppSettings(controllerModel: "controller", translatorModel: "translator")
        let job = try await pipeline.createOutlineJob(name: "Empty", sources: [SourceDocument(name: "empty.txt", text: "A short passage.")], series: false, settings: settings)
        do {
            _ = try await pipeline.run(jobID: job.id, settings: settings)
            XCTFail("Expected the empty completion diagnostic")
        } catch let error as LMStudioError {
            guard case .emptyCompletion(_, _, let finishReason, _, _, _, _, let completionTokens, _) = error else {
                return XCTFail("Expected an empty-completion diagnostic")
            }
            XCTAssertEqual(finishReason, "length")
            XCTAssertEqual(completionTokens, 10)
            XCTAssertFalse(error.localizedDescription.contains("messages"))
        }
        XCTAssertEqual(transport.recordedRequests.filter { $0.url?.path == "/v1/chat/completions" }.count, 1)
    }

    func testKeychainCredentialRoundTripUsesIsolatedService() throws {
        let service = "com.crystalagentictranslator.tests.\(UUID().uuidString)"
        let keychain = KeychainCredentialStore(service: service)
        defer { try? keychain.delete(for: .glmCodingPlan) }
        try keychain.save("test-credential", for: .glmCodingPlan)
        XCTAssertEqual(try keychain.credential(for: .glmCodingPlan), "test-credential")
        try keychain.delete(for: .glmCodingPlan)
        XCTAssertNil(try keychain.credential(for: .glmCodingPlan))
    }

    func testLegacyCredentialMigrationClearsSettingsAndPreservesExistingKeychainValue() throws {
        let service = "com.crystalagentictranslator.tests.\(UUID().uuidString)"
        let keychain = KeychainCredentialStore(service: service)
        defer { try? keychain.delete(for: .lmStudio) }
        var legacy = AppSettings(apiToken: "legacy-test-token")
        XCTAssertTrue(try keychain.migrateLegacyCredential(in: &legacy))
        XCTAssertTrue(legacy.apiToken.isEmpty)
        XCTAssertEqual(try keychain.credential(for: .lmStudio), "legacy-test-token")

        try keychain.save("existing-keychain-token", for: .lmStudio)
        var staleLegacy = AppSettings(apiToken: "stale-legacy-token")
        XCTAssertTrue(try keychain.migrateLegacyCredential(in: &staleLegacy))
        XCTAssertTrue(staleLegacy.apiToken.isEmpty)
        XCTAssertEqual(try keychain.credential(for: .lmStudio), "existing-keychain-token")
    }

    func testProfileCredentialsAreIsolatedEvenForTheSameProvider() throws {
        let keychain = KeychainCredentialStore(service: "com.crystalagentictranslator.tests.\(UUID().uuidString)")
        let first = UUID()
        let second = UUID()
        defer {
            try? keychain.delete(for: .vllm, profileID: first)
            try? keychain.delete(for: .vllm, profileID: second)
        }
        try keychain.save("first-test-key", for: .vllm, profileID: first)
        XCTAssertNil(try keychain.credential(for: .vllm, profileID: second))
        XCTAssertNil(try keychain.credential(for: .vllm))
        try keychain.save("second-test-key", for: .vllm, profileID: second)
        try keychain.delete(for: .vllm, profileID: first)
        XCTAssertEqual(try keychain.credential(for: .vllm, profileID: second), "second-test-key")
    }

    func testWorkspaceDiaryPersistsRotatesAndRedactsCredentials() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let diary = WorkspaceDiaryStore(rootURL: root, byteLimit: 4_096, rotationCount: 2)
        let jobID = UUID()
        for index in 0..<35 {
            try await diary.append(level: index == 34 ? .error : .info, category: .pipeline, jobID: jobID,
                                   message: index == 34 ? "Authorization: Bearer test-secret-value" : String(repeating: "事件", count: 80))
        }
        let entries = try await WorkspaceDiaryStore(rootURL: root, byteLimit: 4_096, rotationCount: 2).load()
        XCTAssertLessThan(entries.count, 35)
        XCTAssertTrue(entries.contains { $0.message.contains("[REDACTED]") && !$0.message.contains("test-secret-value") })
        XCTAssertTrue(entries.allSatisfy { $0.jobID == jobID })
    }

    func testWorkspaceDiaryRedactsFullCredentialBeforeTruncating() {
        let credential = String(repeating: "a", count: 32) + "." + String(repeating: "b", count: 20)
        let message = String(repeating: "x", count: 1_985) + credential
        let redacted = WorkspaceDiaryStore.redact(message)
        XCTAssertTrue(redacted.contains("[REDACTED]"))
        XCTAssertFalse(redacted.contains(String(repeating: "a", count: 15)))
        XCTAssertLessThanOrEqual(redacted.count, 2_000)
    }
}

final class URLSessionTransportIntegrationTests: XCTestCase {
    func testLongReasoningPublishesBoundedPreviewsAndPreservesFinalContent() async throws {
        let reasoning = String(repeating: "你", count: 240)
        let frame = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"\(reasoning)\"}}]}\n\n"
        let translation = String(repeating: "译文", count: 3_000)
        let finalFrame = "data: {\"choices\":[{\"delta\":{\"content\":\"\(translation)\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
        let server = try LocalSSEHTTPServer(body: Data((String(repeating: frame, count: 3_020) + finalFrame).utf8))
        let port = try server.start()
        defer { server.stop() }
        let client = LMStudioClient(baseURL: "http://127.0.0.1:\(port)", provider: .vllm)
        let previews = StreamPreviewRecorder()
        let response = try await client.chat(
            model: "reasoning-model", prompt: ChatPrompt(system: "Translate.", user: "日本語"),
            temperature: 0, maxTokens: nil, contextLength: 262_144, streamPreview: true
        ) { previews.record($0, $1) }
        let thoughts = previews.values.filter { $0.kind == "reasoning" }
        XCTAssertFalse(thoughts.isEmpty)
        XCTAssertLessThan(thoughts.count, 100)
        XCTAssertTrue(thoughts.allSatisfy { $0.text.count <= StreamPreviewLimits.reasoning })
        XCTAssertEqual(previews.values.last?.text, String(translation.suffix(StreamPreviewLimits.content)))
        XCTAssertTrue(response.reasoning.isEmpty)
        XCTAssertEqual(response.content, translation)
    }

    func testVLLMReceivesContentAfterLongReasoningStream() async throws {
        let reasoning = String(repeating: "想", count: 512)
        let frame = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"\(reasoning)\"}}]}\n\n"
        let finalFrame = "data: {\"choices\":[{\"delta\":{\"content\":\"你好。\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":42739,\"completion_tokens\":20483}}\n\ndata: [DONE]\n\n"
        let body = Data((String(repeating: frame, count: 40) + finalFrame).utf8)
        let server = try LocalSSEHTTPServer(body: body)
        let port = try server.start()
        defer { server.stop() }
        let client = LMStudioClient(baseURL: "http://127.0.0.1:\(port)", provider: .vllm)
        let source = String(repeating: "日本語の長編小説。", count: 1_000)
        let response = try await client.chat(model: "reasoning-model", prompt: ChatPrompt(system: "Translate.", user: source),
                                             temperature: 0.3, maxTokens: nil, contextLength: 128_000)

        XCTAssertEqual(response.reasoning.count, 20_480)
        XCTAssertEqual(response.promptTokens, 42_739)
        XCTAssertEqual(response.completionTokens, 20_483)
        XCTAssertEqual(response.content, "你好。")
        XCTAssertEqual(response.finishReason, "stop")
    }

    func testGLMConnectionAcceptsThinkingOnlyResponseAtSmallBudget() async throws {
        let payload: [String: Any] = [
            "marker": "你",
            "choices": [["delta": ["reasoning_content": "连接检查"], "finish_reason": "length"]],
            "usage": ["prompt_tokens": 12, "completion_tokens": 16]
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        let server = try LocalSSEHTTPServer(body: Data("data: \(json)\n\n".utf8))
        let port = try server.start()
        defer { server.stop() }
        let client = LMStudioClient(baseURL: "http://127.0.0.1:\(port)/api/coding/paas/v4", provider: .glmCodingPlan, transport: URLSessionTransport())

        let models = try await client.testConnection()

        XCTAssertEqual(models.map(\.key), ["glm-5.3-flash"])
    }

    func testChatParsesIncrementalMultilineSSEOverLocalHTTP() async throws {
        let body = Data("data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}],\r\ndata: \"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3}}\r\n\r\ndata: [DONE]\n\n".utf8)
        let server = try LocalSSEHTTPServer(body: body)
        let port = try server.start()
        defer { server.stop() }
        let client = LMStudioClient(baseURL: "http://127.0.0.1:\(port)", transport: URLSessionTransport())

        let response = try await client.chat(
            model: "translator",
            prompt: ChatPrompt(system: "Translate.", user: "Hello."),
            temperature: 0.5,
            maxTokens: 64,
            contextLength: 2_048
        )

        XCTAssertEqual(response.content, "你好")
        XCTAssertEqual(response.promptTokens, 7)
        XCTAssertEqual(response.completionTokens, 3)
    }

    func testChatParsesBareCRAndSplitCRLFSSEOverLocalHTTP() async throws {
        let body = Data("data: {\"choices\":[{\"delta\":{\"content\":\"你\"}}],\r\ndata: \"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3}}\r\rdata: [DONE]\r\r".utf8)
        guard let crlf = body.range(of: Data("\r\n".utf8)) else { return XCTFail("Expected CRLF in test event") }
        let server = try LocalSSEHTTPServer(body: body, splitOffsets: [crlf.lowerBound + 1])
        let port = try server.start()
        defer { server.stop() }
        let client = LMStudioClient(baseURL: "http://127.0.0.1:\(port)", transport: URLSessionTransport())

        let response = try await client.chat(
            model: "translator",
            prompt: ChatPrompt(system: "Translate.", user: "Hello."),
            temperature: 0.5,
            maxTokens: 64,
            contextLength: 2_048
        )

        XCTAssertEqual(response.content, "你")
        XCTAssertEqual(response.promptTokens, 7)
        XCTAssertEqual(response.completionTokens, 3)
    }

    func testEmptyGLMStreamReportsFinishUsageAndReasoningWithoutRequestData() async throws {
        let payload: [String: Any] = [
            "marker": "你",
            "choices": [["delta": ["reasoning_content": "内部思考"], "finish_reason": "length"]],
            "usage": ["prompt_tokens": 17, "completion_tokens": 64]
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        let server = try LocalSSEHTTPServer(body: Data("data: \(json)\n\n".utf8))
        let port = try server.start()
        defer { server.stop() }
        let client = LMStudioClient(
            baseURL: "http://127.0.0.1:\(port)/api/coding/paas/v4",
            apiToken: "fixture-client-token",
            provider: .glmCodingPlan,
            transport: URLSessionTransport()
        )
        do {
            _ = try await client.chat(model: "glm-5.3-flash", prompt: ChatPrompt(system: "private system text", user: "private source text"), temperature: 1, maxTokens: 6_000, contextLength: 8_192)
            XCTFail("Expected an empty-completion diagnostic")
        } catch let caughtError as LMStudioError {
            guard case .emptyCompletion(let provider, let model, let finishReason, let promptEstimate, let contextLength, let maxTokens, let promptTokens, let completionTokens, let reasoningCharacters) = caughtError else {
                return XCTFail("Expected an empty-completion diagnostic")
            }
            XCTAssertEqual(provider, "GLM Coding Plan")
            XCTAssertEqual(model, "glm-5.3-flash")
            XCTAssertEqual(finishReason, "length")
            XCTAssertGreaterThan(promptEstimate, 0)
            XCTAssertEqual(contextLength, 8_192)
            XCTAssertEqual(maxTokens, 6_000)
            XCTAssertEqual(promptTokens, 17)
            XCTAssertEqual(completionTokens, 64)
            XCTAssertEqual(reasoningCharacters, 4)
            let description = caughtError.localizedDescription
            XCTAssertFalse(description.contains("fixture-client-token"))
            XCTAssertFalse(description.contains("private source text"))
            XCTAssertFalse(description.contains("private system text"))
        } catch {
            XCTFail("Unexpected error type")
        }
    }

    func testRemoteFinishReasonAndUsageAreRetainedWithText() async throws {
        let payload: [String: Any] = [
            "choices": [["delta": ["content": "你译文"], "finish_reason": "length"]],
            "usage": ["prompt_tokens": 19, "completion_tokens": 43]
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        let server = try LocalSSEHTTPServer(body: Data("data: \(json)\n\n".utf8))
        let port = try server.start()
        defer { server.stop() }
        let client = LMStudioClient(baseURL: "http://127.0.0.1:\(port)", transport: URLSessionTransport())
        let response = try await client.chat(model: "translator", prompt: ChatPrompt(system: "Translate.", user: "Source."), temperature: 0, maxTokens: 64, contextLength: 2_048)
        XCTAssertEqual(response.content, "你译文")
        XCTAssertEqual(response.finishReason, "length")
        XCTAssertEqual(response.promptTokens, 19)
        XCTAssertEqual(response.completionTokens, 43)
    }

    func testVLLMReportsProviderContextErrorWithoutExposingBody() async throws {
        let json = #"{"error":{"message":"This model's maximum context length is 8192 tokens. 你 private text.","type":"BadRequestError","code":400}}"#
        let server = try LocalSSEHTTPServer(body: Data(json.utf8), statusLine: "400 Bad Request")
        let port = try server.start()
        defer { server.stop() }
        let client = LMStudioClient(baseURL: "http://127.0.0.1:\(port)", provider: .vllm, transport: URLSessionTransport())
        do {
            _ = try await client.chat(model: "translator", prompt: .init(system: "Translate.", user: "Source."),
                temperature: 0, maxTokens: 64, contextLength: 32_768)
            XCTFail("Expected the provider to reject the prompt")
        } catch let error as LMStudioError {
            guard case .providerContextExceeded = error else { return XCTFail("Expected a context error") }
            XCTAssertFalse(error.localizedDescription.contains("private text"))
        }
    }

    func testProviderErrorObjectInSSEIsSurfacedWithoutRawRequestOrCredential() async throws {
        let payload: [String: Any] = ["marker": "你", "error": ["message": "Rejected secret request fixture-client-token", "type": "invalid_request_error", "code": 401]]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        let server = try LocalSSEHTTPServer(body: Data("data: \(json)\n\n".utf8))
        let port = try server.start()
        defer { server.stop() }
        let client = LMStudioClient(
            baseURL: "http://127.0.0.1:\(port)/api/coding/paas/v4",
            apiToken: "fixture-client-token",
            provider: .glmCodingPlan,
            transport: URLSessionTransport()
        )
        do {
            _ = try await client.chat(model: "glm-5.3-flash", prompt: ChatPrompt(system: "hidden", user: "secret request"), temperature: 1, maxTokens: 64, contextLength: 2_048)
            XCTFail("Expected a provider stream error")
        } catch LMStudioError.providerStreamError(let message) {
            XCTAssertTrue(message.contains("GLM Coding Plan"))
            XCTAssertTrue(message.contains("glm-5.3-flash"))
            XCTAssertTrue(message.contains("type=invalid_request_error"))
            XCTAssertTrue(message.contains("code=401"))
            XCTAssertFalse(message.contains("fixture-client-token"))
            XCTAssertFalse(message.contains("secret request"))
            XCTAssertFalse(message.contains("Rejected"))
        } catch {
            XCTFail("Unexpected error type")
        }
    }
}

final class LMStudioTransportSecurityTests: XCTestCase {
    func testHTTPErrorRedactsCredentialEchoFromResponseBody() async throws {
        let credential = "mock-credential-value-123"
        let body = Data("Rejected credential: \(credential)".utf8)
        let client = LMStudioClient(
            baseURL: "http://127.0.0.1:1234",
            apiToken: credential,
            transport: APIErrorEchoTransport(payload: HTTPPayload(data: body, statusCode: 401))
        )
        do {
            _ = try await client.models()
            XCTFail("Expected an unauthorized response")
        } catch LMStudioError.http(let status, let message) {
            XCTAssertEqual(status, 401)
            XCTAssertTrue(message.contains("[REDACTED]"))
            XCTAssertFalse(message.contains(credential))
        } catch {
            XCTFail("Unexpected error type")
        }
    }

    func testPlainHTTPIsRejectedForNonLoopbackHosts() async throws {
        let transport = MockLMStudioTransport()
        let client = LMStudioClient(baseURL: "http://api.example.com:1234", transport: transport)

        do {
            _ = try await client.models()
            XCTFail("Remote plaintext HTTP must be rejected")
        } catch LMStudioError.insecureBaseURL {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(transport.recordedRequests.isEmpty)
    }

    func testLoopbackHTTPAndRemoteHTTPSAreAllowed() async throws {
        for baseURL in ["http://127.0.0.1:1234", "http://127.4.5.6:1234", "http://[::1]:1234", "http://localhost:1234", "https://api.example.com"] {
            let transport = MockLMStudioTransport()
            let client = LMStudioClient(baseURL: baseURL, transport: transport)
            _ = try await client.models()
            XCTAssertEqual(transport.recordedRequests.first?.url?.scheme, URL(string: baseURL)?.scheme)
        }
    }

    func testInvalidURLAndUnsupportedSchemeAreRejected() async throws {
        for baseURL in ["not a url", "ftp://localhost:1234"] {
            let transport = MockLMStudioTransport()
            let client = LMStudioClient(baseURL: baseURL, transport: transport)
            do {
                _ = try await client.models()
                XCTFail("Invalid LM Studio URL must be rejected: \(baseURL)")
            } catch LMStudioError.invalidBaseURL {
            } catch {
                XCTFail("Unexpected error for \(baseURL): \(error)")
            }
            XCTAssertTrue(transport.recordedRequests.isEmpty)
        }
    }
}

private struct APIErrorEchoTransport: LMStudioTransport {
    var payload: HTTPPayload

    func send(_ request: URLRequest) async throws -> HTTPPayload { payload }

    func stream(_ request: URLRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in continuation.finish() }
    }
}

private func plannerTestGuide() -> TranslationGuide {
    TranslationGuide(titleZh: "测试作品", sourceLanguage: "日语", genre: "小说", synopsis: "初读剧情。",
                     style: .init(narration: "第一人称", tone: "平实", diction: "自然", dialogue: "口语", punctuation: "中文标点"),
                     rules: ["保留语气", "术语一致", "保留段落"])
}

private func plannerTestJSON(_ guide: TranslationGuide) -> String {
    guard let data = try? JSONEncoder().encode(guide) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
}

final class DirectBatchTranslationTests: XCTestCase {
    private func tempRoot() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    private func pipeline(_ store: JobStore, _ transport: any LMStudioTransport) -> TranslationPipeline {
        TranslationPipeline(store: store, client: LMStudioClient(baseURL: "http://127.0.0.1:8000", provider: .vllm, transport: transport))
    }

    private static func input(_ user: String) -> String {
        user.components(separatedBy: "【源文】\n").last?.components(separatedBy: "\n\n【约束要求】").first ?? ""
    }

    private func inputs(_ transport: MockLMStudioTransport) -> [String] {
        transport.recordedRequests.compactMap { request in
            guard let body = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any],
                  let messages = body["messages"] as? [[String: String]], let user = messages.last?["content"] else { return nil }
            return user
        }
    }

    private func ids(in prompt: String) throws -> [Int] {
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.input(prompt).utf8)) as? [[String: Any]])
        return rows.compactMap { $0["id"] as? Int }
    }

    func testDirectBatchCompletesOnlyMissingIDsAndPreservesLayout() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport(chatResponses: [
            #"{"sentences":[{"id":3,"translation":"点了点头。"},{"id":1,"translation":"「走吧！」"},{"id":2,"translation":""}]}"#,
            // ID 3 is between 2 and 4, but wasn't requested during supplementation.
            #"{"sentences":[{"id":3,"translation":"错误覆盖。"},{"id":4,"translation":"她望向天空。"}]}"#,
            #"{"sentences":[{"id":4,"translation":"她望向天空。"}]}"#,
            #"{"sentences":[{"id":2,"translation":"来得及吗？"}]}"#
        ])
        let pipeline = pipeline(store, transport)
        var settings = AppSettings(provider: .vllm, controllerModel: "", translatorModel: "translator")
        let source = SourceDocument(name: "01.txt", text: "「行こう！」\n\n　間に合う？\n\n　僕はうなずいた。\n\n　空を見た。")
        let job = try await pipeline.createJob(name: "Direct", sources: [source], series: true, settings: settings)
        let persisted = try await store.loadJob(id: job.id)
        XCTAssertEqual(persisted?.workflow, .batch)
        var guide = try XCTUnwrap(job.guide)
        guide.terms = [GlossaryEntry(source: "空", target: "天空")]
        _ = try await pipeline.updateGuide(jobID: job.id, guide: guide)
        settings.translationWorkflow = .outline // A new configuration does not change a saved job's workflow.
        let result = try await pipeline.run(jobID: job.id, settings: settings)
        let requests = inputs(transport)
        XCTAssertEqual(try requests.map { try ids(in: $0) }, [[1, 2, 3, 4], [2, 4], [2, 4], [2]])
        XCTAssertTrue(requests[0].contains("空→天空"))
        XCTAssertTrue(requests[2].contains("句子编号 3 不在本批输入中"))
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.controllerTokens, 0)
        XCTAssertNil(result.chunks[0].reviewScore)
        XCTAssertEqual(result.chunks[0].finalTranslation, "「走吧！」\n\n　来得及吗？\n\n　点了点头。\n\n　她望向天空。")
    }

    func testDirectBatchSavesSameFileResultsBeforePauseAndResumesInOrder() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let saved = expectation(description: "first fragment committed")
        let overlap = expectation(description: "second fragment entered provider")
        let base = MockLMStudioTransport(chatResponses: [#"{"sentences":[{"id":1,"translation":"前半。"}]}"#])
        let transport = ObservedChatTransport(base: base, firstWaveSize: 2, beforeReply: { user in
            if Self.input(user).contains("後半") {
                overlap.fulfill()
                try await Task.sleep(for: .seconds(20))
            }
        })
        let engine = pipeline(store, transport)
        let settings = AppSettings(provider: .vllm, maxChunkCharacters: 256, concurrentRequests: 2)
        let source = SourceDocument(name: "01.txt", text: "前半\(String(repeating: "の言葉", count: 48))。\n\n後半\(String(repeating: "の言葉", count: 48))。")
        let job = try await engine.createJob(name: "Concurrent", sources: [source], series: true, settings: settings)
        XCTAssertEqual(job.chunks.count, 2)
        let run = Task {
            try await engine.run(jobID: job.id, settings: settings) { event in
                if case .chunk(_, 0) = event { saved.fulfill() }
            }
        }
        await fulfillment(of: [overlap, saved], timeout: 5)
        let liveOutput = try await store.output(jobID: job.id, fileIndex: 0)
        XCTAssertEqual(liveOutput, "前半。\n\n【待翻译：片段 2】")
        run.cancel()
        let paused = try await run.value
        let peak = await transport.probe.peak[.translation]
        XCTAssertEqual(peak, 2)
        XCTAssertEqual(paused.status, .paused)
        XCTAssertEqual(paused.chunks[0].status, .done)
        let resume = MockLMStudioTransport(chatResponses: [#"{"sentences":[{"id":1,"translation":"后半。"}]}"#])
        let result = try await pipeline(store, resume).run(jobID: job.id, settings: settings)
        let requests = inputs(resume)
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(Self.input(requests[0]).contains("後半"))
        XCTAssertEqual(result.chunks.map(\.finalTranslation), ["前半。", "后半。"])
    }

    func testExhaustedBatchKeepsOtherResultsAndRetriesOnlyMissingChunk() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport { user in
            let input = Self.input(user)
            if input.contains("First") { return #"{"sentences":[{"id":1,"translation":"第一句。"}]}"# }
            if input.contains("Missing") { return #"{"sentences":[]}"# }
            return #"{"sentences":[{"id":1,"translation":"另一章节。"}]}"#
        }
        let engine = pipeline(store, transport)
        let settings = AppSettings(provider: .vllm)
        let sources = [SourceDocument(name: "01.txt", text: "First.\n\nMissing."), SourceDocument(name: "02.txt", text: "Second.")]
        let job = try await engine.createJob(name: "Isolated", sources: sources, series: true, settings: settings)
        let first = try await engine.run(jobID: job.id, settings: settings)
        XCTAssertEqual(first.status, .failed)
        XCTAssertEqual(first.completedCount, 1)
        XCTAssertEqual(first.chunks[0].attempts.count, 0)
        XCTAssertNotNil(first.chunks[0].translationFailure)
        XCTAssertEqual(first.chunks[0].finalTranslation, "")
        XCTAssertEqual(first.chunks[1].finalTranslation, "另一章节。")
        do {
            _ = try await engine.editTranslation(jobID: job.id, chunkIndex: 0, translation: " \n　", settings: settings)
            XCTFail("Blank edits must leave the incomplete fragment and checkpoint intact")
        } catch TranslationPipelineError.emptyTranslation {
            let saved = try await store.loadJob(id: job.id)
            XCTAssertEqual(saved?.chunks[0], first.chunks[0])
        }
        let retry = MockLMStudioTransport(chatResponses: [#"{"sentences":[{"id":2,"translation":"补上漏句。"}]}"#])
        let reopenedStore = JobStore(rootURL: root)
        let result = try await pipeline(reopenedStore, retry).run(jobID: job.id, settings: settings)
        XCTAssertEqual(result.status, .completed)
        XCTAssertNil(result.chunks[0].translationFailure)
        XCTAssertEqual(result.chunks.map(\.finalTranslation), ["第一句。\n\n补上漏句。", "另一章节。"])
        XCTAssertEqual(try inputs(retry).map { try ids(in: $0) }, [[2]])
        let checkpoint = await reopenedStore.loadBatchCheckpoint(jobID: job.id, chunkID: job.chunks[0].id)
        XCTAssertNil(checkpoint)
    }

    func testDirectBatchSplitsWhenProviderRejectsContextLength() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let base = MockLMStudioTransport(chatResponses: [
            #"{"sentences":[{"id":1,"translation":"一只鸟。"}]}"#,
            #"{"sentences":[{"id":2,"translation":"又一只鸟。"}]}"#
        ])
        let transport = ObservedChatTransport(base: base, beforeReply: { user in
            let input = Self.input(user)
            if input.contains("A bird") && input.contains("Another bird") { throw LMStudioError.providerContextExceeded }
        })
        let engine = pipeline(store, transport)
        let settings = AppSettings(provider: .vllm)
        let job = try await engine.createJob(name: "Context", sources: [.init(name: "01.txt", text: "A bird.\n\nAnother bird.")],
            series: false, settings: settings)
        let result = try await engine.run(jobID: job.id, settings: settings)
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(try inputs(base).map { try ids(in: $0) }, [[1], [2]])
        for request in base.recordedRequests {
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
            let system = try XCTUnwrap(messages.first?["content"])
            XCTAssertFalse(system.contains("A bird") || system.contains("Another bird"),
                "Context recovery must not reinsert the removed sentences in adjacent text")
        }
        XCTAssertEqual(result.chunks[0].finalTranslation, "一只鸟。\n\n又一只鸟。")
    }

    func testAutomaticBatchLanguageUsesSavedTranslationReference() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport(chatResponses: [#"{"sentences":[{"id":1,"translation":"鸟儿飞过森林。"}]}"#])
        let engine = pipeline(store, transport)
        let settings = AppSettings(provider: .vllm, sourceLanguage: "auto")
        let job = try await engine.createJob(name: "French", sources: [.init(name: "01.txt", text: "Les oiseaux traversent la foret.")],
            series: false, settings: settings)
        var guide = try XCTUnwrap(job.guide)
        guide.sourceLanguage = "法语"
        _ = try await engine.updateGuide(jobID: job.id, guide: guide)
        let result = try await engine.run(jobID: job.id, settings: settings)
        XCTAssertEqual(result.status, .completed)
        XCTAssertTrue(try XCTUnwrap(inputs(transport).first).contains("请将以下法语"))
    }

    func testDirectBatchCanEnableModelReviewAndUseItsRevision() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JobStore(rootURL: root)
        let transport = MockLMStudioTransport(chatResponses: [
            #"{"sentences":[{"id":1,"translation":"第一稿。"}]}"#,
            #"{"scores":{"accuracy":4,"completeness":5,"terminology":10,"fluency":8,"style":8},"issues":[],"revision_instructions":["补回主语"],"verdict":"revise","comment":"漏译主语。"}"#,
            #"{"sentences":[{"id":1,"translation":"我是主语。"}]}"#
        ])
        let engine = pipeline(store, transport)
        let settings = AppSettings(provider: .vllm, maxRetries: 1, batchModelReview: true)
        let job = try await engine.createJob(name: "Review", sources: [.init(name: "01.txt", text: "First.")], series: false, settings: settings)
        let result = try await engine.run(jobID: job.id, settings: settings)
        XCTAssertEqual(inputs(transport).count, 4)
        XCTAssertTrue(inputs(transport)[2].contains("修订要求：补回主语"))
        XCTAssertEqual(result.chunks[0].finalTranslation, "我是主语。")
        XCTAssertEqual(result.chunks[0].reviewScore, 100)
    }
}

private final class MockLMStudioTransport: LMStudioTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var loaded: [String: (id: String, context: Int)] = [:]
    private var requests: [URLRequest] = []
    private var chatResponses: [String]
    private var chatFinishReasons: [String]
    private var scoutRequests = 0
    private let cancelChatWhenUserContains: String?
    private let longScoutMemory: Bool
    private let responseForPrompt: @Sendable (String) -> String?

    init(initiallyLoaded: [String: (id: String, context: Int)] = [:], chatResponses: [String] = [], cancelChatWhenUserContains: String? = nil, longScoutMemory: Bool = false, chatFinishReasons: [String] = [], responseForPrompt: @escaping @Sendable (String) -> String? = { _ in nil }) {
        loaded = initiallyLoaded
        self.chatResponses = chatResponses
        self.cancelChatWhenUserContains = cancelChatWhenUserContains
        self.longScoutMemory = longScoutMemory
        self.chatFinishReasons = chatFinishReasons
        self.responseForPrompt = responseForPrompt
    }

    func enqueueChatResponses(_ responses: [String]) {
        withLock { chatResponses.append(contentsOf: responses) }
    }

    var recordedRequests: [URLRequest] {
        withLock { requests }
    }

    func send(_ request: URLRequest) async throws -> HTTPPayload {
        try respond(to: request)
    }

    private func respond(to request: URLRequest) throws -> HTTPPayload {
        lock.lock()
        defer { lock.unlock() }
        requests.append(request)
        let path = request.url?.path ?? ""
        if path == "/api/v1/models" {
            let models: [[String: Any]] = Set(["controller", "translator"]).union(loaded.keys).sorted().map { key in
                let instance = loaded[key].map { ["id": $0.id, "config": ["context_length": $0.context]] as [String: Any] }
                return ["key": key, "display_name": key, "type": "llm", "loaded_instances": instance.map { [$0] } ?? []]
            }
            return HTTPPayload(data: try JSONSerialization.data(withJSONObject: ["models": models]), statusCode: 200)
        }
        if path == "/api/v1/models/load" {
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any] ?? [:]
            let model = body["model"] as? String ?? "unknown"
            let id = "instance-\(model)"
            loaded[model] = (id, body["context_length"] as? Int ?? 32_768)
            return HTTPPayload(data: try JSONSerialization.data(withJSONObject: ["type": "llm", "instance_id": id, "status": "loaded"]), statusCode: 200)
        }
        if path == "/api/v1/models/unload" {
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any] ?? [:]
            let id = body["instance_id"] as? String ?? ""
            loaded = loaded.filter { $0.value.id != id }
            return HTTPPayload(data: try JSONSerialization.data(withJSONObject: ["instance_id": id]), statusCode: 200)
        }
        if path.hasSuffix("/v1/models") {
            return HTTPPayload(data: Data(#"{"data":[{"id":"served/model","object":"model"}]}"#.utf8), statusCode: 200)
        }
        return HTTPPayload(data: Data(), statusCode: 404)
    }

    func stream(_ request: URLRequest) -> AsyncThrowingStream<String, Error> {
        withLock { requests.append(request) }
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        let messages = body["messages"] as? [[String: String]] ?? []
        let user = messages.last?["content"] ?? ""
        if let marker = cancelChatWhenUserContains, user.contains(marker) {
            return AsyncThrowingStream { continuation in continuation.finish(throwing: CancellationError()) }
        }
        var response: String
        if let override = responseForPrompt(user) {
            response = override
        } else if user.contains("通读原文") || user.contains("按原文顺序合并大纲") {
            response = #"{"title_zh":"测试作品","source_language":"英语","genre":"小说","synopsis":"一段测试故事。","style":{"narration":"第一人称","tone":"平实","diction":"自然","dialogue":"口语","punctuation":"中文标点"},"characters":[],"terms":[],"rules":["忠实原文","术语一致","保留段落"]}"#
        } else if user.contains("预读第") {
            response = ##"{"summary":"主人公打招呼。","new_terms":[],"translation_notes":[],"memory":"# 剧情记忆\n## 主线进展\n- 主人公与人见面。\n## 人物状态\n- 主人公在场。\n## 伏笔与悬念\n- 暂无。\n## 最新进展\n主人公问候对方。"}"##
        } else if user.contains("审校第") {
            response = #"{"scores":{"accuracy":10,"completeness":10,"terminology":10,"fluency":10,"style":10},"issues":[],"revision_instructions":[],"verdict":"pass","comment":"准确流畅。"}"#
        } else {
            response = user.contains("【源文】") && user.contains("龙王") ? "译王" + String(repeating: "乙", count: 130) + "。" : "你好。"
        }
        if user.contains("预读第") && user.contains("龙王") {
            let scoutNumber = withLock { scoutRequests += 1; return scoutRequests }
            if scoutNumber == 1 {
                response = #"{"summary":"龙王出场。","new_terms":[{"source":"龙王","target":"龙王","category":"人名","note":"角色名"}],"translation_notes":[],"memory":"龙王出现并继续前进，故事仍在展开。"}"#
            }
        }
        if longScoutMemory && user.contains("预读第") {
            let memory = String(repeating: "记", count: 5_000)
            response = #"{"summary":"人物继续前进。","new_terms":[],"translation_notes":[],"memory":"MEMORYPLACEHOLDER"}"#.replacingOccurrences(of: "MEMORYPLACEHOLDER", with: memory)
        }
        response = withLock { chatResponses.isEmpty ? response : chatResponses.removeFirst() }
        let finishReason = withLock { chatFinishReasons.isEmpty ? "stop" : chatFinishReasons.removeFirst() }
        let eventObject: [String: Any] = ["choices": [["delta": ["content": response], "finish_reason": finishReason]], "usage": ["prompt_tokens": 10, "completion_tokens": 10]]
        let event = String(data: (try? JSONSerialization.data(withJSONObject: eventObject)) ?? Data(), encoding: .utf8) ?? "{}"
        return AsyncThrowingStream { continuation in
            continuation.yield(event)
            continuation.finish()
        }
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

private actor ChatConcurrencyProbe {
    enum Stage: String {
        case plannerRead, plannerMerge, scout, translation, review
    }

    private var active: [Stage: Int] = [:]
    private(set) var peak: [Stage: Int] = [:]
    private(set) var totalPeak = 0

    func start(_ stage: Stage) {
        active[stage, default: 0] += 1
        peak[stage] = max(peak[stage, default: 0], active[stage, default: 0])
        totalPeak = max(totalPeak, active.values.reduce(0, +))
    }

    func finish(_ stage: Stage) {
        active[stage, default: 0] -= 1
    }

    func waitForFirstWave(_ count: Int, stage: Stage) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while peak[stage, default: 0] < count, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private struct ObservedChatTransport: LMStudioTransport {
    var base = MockLMStudioTransport()
    let probe = ChatConcurrencyProbe()
    var firstWaveSize = 1
    var beforeReply: @Sendable (String) async throws -> Void = { _ in }

    func send(_ request: URLRequest) async throws -> HTTPPayload {
        try await base.send(request)
    }

    func stream(_ request: URLRequest) -> AsyncThrowingStream<String, Error> {
        let body = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        let messages = body?["messages"] as? [[String: String]]
        let user = messages?.last?["content"] ?? ""
        let stage: ChatConcurrencyProbe.Stage
        if user.contains("专名译法暂定") {
            stage = .plannerRead
        } else if user.contains("按原文顺序合并大纲") {
            stage = .plannerMerge
        } else if user.contains("预读第") {
            stage = .scout
        } else if user.contains("审校第") {
            stage = .review
        } else {
            stage = .translation
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                await probe.start(stage)
                do {
                    if stage != .scout && stage != .plannerMerge { try await probe.waitForFirstWave(firstWaveSize, stage: stage) }
                    try await beforeReply(user)
                    for try await event in base.stream(request) { continuation.yield(event) }
                    await probe.finish(stage)
                    continuation.finish()
                } catch {
                    await probe.finish(stage)
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private final class StreamPreviewRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(kind: String, text: String)] = []

    func record(_ kind: String, _ text: String) {
        lock.withLock { events.append((kind, text)) }
    }

    var values: [(kind: String, text: String)] { lock.withLock { events } }
}

private final class LocalSSEHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "translator.tests.local-sse")
    private let ready = DispatchSemaphore(value: 0)
    private let responseFragments: [Data]
    private var listeningPort: UInt16?

    init(body: Data, splitOffsets: [Int] = [], statusLine: String = "200 OK") throws {
        listener = try NWListener(using: .tcp, on: .any)
        guard let marker = body.range(of: Data("你".utf8)) else { throw LMStudioError.invalidResponse }
        let header = Data("HTTP/1.1 \(statusLine)\r\nContent-Type: text/event-stream\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        let offsets = Set([marker.lowerBound + 1] + splitOffsets).filter { $0 > 0 && $0 < body.count }.sorted()
        var fragments: [Data] = []
        var start = 0
        for offset in offsets {
            fragments.append(Data(body[start..<offset]))
            start = offset
        }
        fragments.append(Data(body[start...]))
        responseFragments = [header] + fragments
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.listeningPort = self?.listener.port?.rawValue
                self?.ready.signal()
            case .failed:
                self?.ready.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            connection.start(queue: self.queue)
            self.receiveRequest(connection, buffered: Data())
        }
    }

    func start() throws -> UInt16 {
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let listeningPort else { throw LMStudioError.invalidBaseURL }
        return listeningPort
    }

    func stop() { listener.cancel() }

    deinit { listener.cancel() }

    private func receiveRequest(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, complete, error in
            guard let self, error == nil else { connection.cancel(); return }
            let request = buffered + (data ?? Data())
            if let boundary = request.range(of: Data("\r\n\r\n".utf8)) {
                let headers = String(decoding: request[..<boundary.lowerBound], as: UTF8.self)
                let contentLength = headers.components(separatedBy: "\r\n").compactMap { line -> Int? in
                    let parts = line.split(separator: ":", maxSplits: 1)
                    guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
                    return Int(parts[1].trimmingCharacters(in: .whitespaces))
                }.first ?? 0
                if request.count - boundary.upperBound >= contentLength {
                    self.sendNext(connection, index: 0)
                    return
                }
            }
            if complete { connection.cancel() } else { self.receiveRequest(connection, buffered: request) }
        }
    }

    private func sendNext(_ connection: NWConnection, index: Int) {
        let last = index == responseFragments.count - 1
        connection.send(content: responseFragments[index], contentContext: last ? .finalMessage : .defaultMessage,
                        isComplete: true, completion: .contentProcessed { [weak self] error in
            guard error == nil, let self else { connection.cancel(); return }
            if last {
                // Let the client consume the final response and close its side of the connection.
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { _, _, _, _ in
                    connection.cancel()
                }
            } else {
                self.sendNext(connection, index: index + 1)
            }
        })
    }
}
