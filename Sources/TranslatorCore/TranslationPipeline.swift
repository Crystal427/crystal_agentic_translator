import Foundation
import CryptoKit

public enum TranslationPipelineError: Error, LocalizedError {
    case missingJob
    case noSourceText
    case emptyTranslation
    case missingGuide
    case plannerContextExceeded
    case invalidStructuredOutput(String)

    public var errorDescription: String? {
        switch self {
        case .missingJob: return "The translation task could not be found."
        case .noSourceText: return "Add at least one non-empty text file."
        case .emptyTranslation: return "请填写译文后再保存。"
        case .missingGuide: return "The outline could not be generated. Check the controller model and try again."
        case .plannerContextExceeded: return "The accumulated translation guide leaves no safe context for the next planning window. Reduce the guide or increase the controller context."
        case .invalidStructuredOutput(let reason): return "模型输出未通过结构校验：\(reason)"
        }
    }
}

enum TranslationOutputBudget {
        static func maxTokens(source: String, provider: ModelProvider) -> Int {
            let contentTokens = max(1_024, TranslationTextMetrics.estimatedTokens(source) * 2 + 512)
            guard provider == .glmCodingPlan else { return contentTokens }
            return contentTokens + max(12_288, contentTokens)
        }
}

public struct TranslationPipeline: Sendable {
    private struct PlannerWindow {
        var text: String
        var fileIndex: Int
        var fileName: String
        var startOffset: Int
        var endOffset: Int
        var sections: [DocumentSection]
        var outputReservation: Int
    }

    private let store: JobStore
    private let client: LMStudioClient

    public init(store: JobStore, client: LMStudioClient) {
        self.store = store
        self.client = client
    }

    /// Checks whether a fresh planning request can fit before a queued job is removed.
    public func validateInitialPlannerContext(settings: AppSettings) throws {
        _ = try plannerWindow(fileIndex: 0, fileName: "", characters: ["あ"], startOffset: 0,
                              existing: nil, sections: [], windowIndex: 1, settings: settings)
    }

    public func createJob(name: String, sources: [SourceDocument], series: Bool, settings: AppSettings) async throws -> TranslationJob {
        let direct = settings.translationWorkflow == .batch
        let modelContext = if settings.provider == .vllm {
            settings.controllerContext
        } else if direct {
            settings.batchModelReview ? min(settings.controllerContext, settings.effectiveTranslatorContext)
                : settings.effectiveTranslatorContext
        } else {
            min(settings.controllerContext, settings.effectiveTranslatorContext)
        }
        // A review can include both the source and its translation as well as adjacent text.
        // Budget for both, with space for carryover and instructions.
        let contextAfterInstructions = max(0, max(0, modelContext) - 4_096)
        let contentBudget = direct ? contextAfterInstructions
            : max(0, max(0, contextAfterInstructions - settings.memoryMaxCharacters) - settings.summaryMaxCharacters)
        var normalizedSources: [SourceDocument] = []
        var chunks: [TranslationChunk] = []
        var documentSections: [DocumentSection] = []
        for source in sources {
            let normalized = TextProcessor.normalize(source.text)
            guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let estimatedDensity = Double(estimateTokens(normalized)) / Double(normalized.count)
            // Size mixed text for its CJK passages and reserve room for a CJK translation.
            let cjk = normalized.unicodeScalars.contains(where: TranslationTextMetrics.isCJKScript)
            let sourceDensity = max(cjk ? 1 : 0.3, estimatedDensity)
            let translationDensity = max(1, sourceDensity)
            let adjacentLimit = Double(contentBudget / 4) / sourceDensity
            let adjacentCharacters = Int(min(Double(max(0, settings.contextCharacters)), adjacentLimit))
            let remainingBudget = Double(contentBudget) - 2 * Double(adjacentCharacters) * sourceDensity
            let alignmentDensity: Double
            if direct || settings.sentenceAlignedTranslation {
                let sentenceEstimate = normalized.reduce(into: 1) { count, character in
                    if character.isNewline || "。！？.!?".contains(character) { count += 1 }
                }
                // The numbered review prompt carries the source, the translation and keys for each pair.
                alignmentDensity = 24 * Double(sentenceEstimate) / Double(normalized.count)
            } else {
                alignmentDensity = 0
            }
            let chunkLimit = max(256, remainingBudget / (sourceDensity + translationDensity + alignmentDensity))
            let chunkCharacters = chunkLimit < Double(settings.maxChunkCharacters) ? Int(chunkLimit) : settings.maxChunkCharacters
            let document = SourceDocument(id: source.id, name: source.name, text: normalized)
            normalizedSources.append(document)
            let fileIndex = normalizedSources.count - 1
            let sections = TextChunker.detectSections(fileIndex: fileIndex, fileName: source.name, text: normalized)
            documentSections.append(contentsOf: sections)
            let fileChunks = TextChunker.makeChunks(
                fileIndex: fileIndex,
                fileName: source.name,
                text: normalized,
                maxCharacters: chunkCharacters,
                contextCharacters: adjacentCharacters
            )
            var sourceOffset = 0
            for var chunk in fileChunks {
                let chunkStart = sourceOffset
                let chunkEnd = chunkStart + chunk.rawText.count
                let contentStart = chunkStart + chunk.leadingWhitespace.count
                let contentEnd = contentStart + chunk.source.count
                if let section = sections.first(where: { $0.startOffset < contentEnd && $0.endOffset > contentStart }) {
                    chunk.sectionID = section.id
                    chunk.sectionTitle = section.title
                }
                sourceOffset = chunkEnd
                chunk.index = chunks.count
                chunks.append(chunk)
            }
        }
        guard !normalizedSources.isEmpty, !chunks.isEmpty else { throw TranslationPipelineError.noSourceText }
        let jobName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? normalizedSources[0].name : name
        let guide = direct ? TranslationGuide(genre: settings.genre) : nil
        var job = TranslationJob(name: jobName, series: series, sourceFiles: normalizedSources, chunks: chunks,
                                 sections: documentSections, guide: guide, workflow: settings.translationWorkflow)
        job.updatedAt = .now
        try await store.save(job)
        return job
    }

    public func run(jobID: UUID, settings: AppSettings, onEvent: @escaping @Sendable (PipelineEvent) -> Void = { _ in }) async throws -> TranslationJob {
        guard var job = try await store.loadJob(id: jobID) else { throw TranslationPipelineError.missingJob }
        do {
            try Task.checkCancellation()
            let direct = job.workflow == .batch
            for index in job.chunks.indices {
                if job.chunks[index].status == .translating { job.chunks[index].status = .scouted }
                if job.chunks[index].status == .reviewing { job.chunks[index].status = .translated }
                if direct, job.chunks[index].translationFailure != nil {
                    job.chunks[index].status = .scouted
                    job.chunks[index].explicitRetryPending = true
                    job.chunks[index].translationFailure = nil
                    job.chunks[index].needsHumanReview = false
                }
            }
            if job.startedAt == nil { job.startedAt = .now }
            if !direct, job.guide == nil {
                job.status = .planning
                try await persist(job, event: "开始通读并生成翻译大纲", onEvent: onEvent)
                try await generateGuide(for: &job, settings: settings, onEvent: onEvent)
                if settings.pauseAfterOverview {
                    job.status = .awaitingGuide
                    try await persist(job, event: "大纲已生成，等待确认", onEvent: onEvent)
                    return job
                }
            }
            if direct, job.guide == nil { job.guide = TranslationGuide(genre: settings.genre) }
            job.status = .running
            job.error = nil
            try await persist(job, event: direct ? "开始按编号直接分批翻译" : "开始分批翻译", onEvent: onEvent)

            while true {
                try Task.checkCancellation()
                let pending = job.chunks.indices.filter { ![.done, .flagged].contains(job.chunks[$0].status) }
                guard !pending.isEmpty else { break }
                let batch = Array(pending.prefix(max(settings.batchSize, settings.requestConcurrency)))
                if direct {
                    for index in batch where job.chunks[index].status == .pending { job.chunks[index].status = .scouted }
                } else {
                    try await scout(batch: batch, job: &job, settings: settings, onEvent: onEvent)
                }
                try await translateAndReview(batch: batch, job: &job, settings: settings, onEvent: onEvent)
            }
            let unresolved = job.chunks.filter { $0.translationFailure != nil }.count
            job.status = unresolved == 0 ? .completed : .failed
            job.error = unresolved == 0 ? nil : "\(unresolved) 个片段仍缺少完整译文。重新运行可继续补译。"
            try await persist(job, event: job.error ?? "翻译任务完成", onEvent: onEvent)
            return job
        } catch is CancellationError {
            for index in job.chunks.indices {
                if job.chunks[index].status == .translating { job.chunks[index].status = .scouted }
                if job.chunks[index].status == .reviewing { job.chunks[index].status = .translated }
            }
            job.status = .paused
            job.updatedAt = .now
            try await store.save(job)
            onEvent(.status(jobID: jobID, message: "任务已暂停，可从断点继续"))
            return job
        } catch {
            job.status = .failed
            let safeError = WorkspaceDiaryStore.redact(error.localizedDescription)
            job.error = safeError
            job.updatedAt = .now
            try await store.save(job)
            onEvent(.log(jobID: jobID, message: safeError))
            throw error
        }
    }

    public func updateGuide(jobID: UUID, guide: TranslationGuide) async throws -> TranslationJob {
        guard var job = try await store.loadJob(id: jobID) else { throw TranslationPipelineError.missingJob }
        job.guide = guide
        if job.status == .awaitingGuide { job.status = .paused }
        job.updatedAt = .now
        try await store.save(job)
        return job
    }

    public func editTranslation(jobID: UUID, chunkIndex: Int, translation: String, settings: AppSettings = AppSettings()) async throws -> TranslationJob {
        guard var job = try await store.loadJob(id: jobID), let index = job.chunks.firstIndex(where: { $0.index == chunkIndex }) else { throw TranslationPipelineError.missingJob }
        if job.workflow == .batch, translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw TranslationPipelineError.emptyTranslation
        }
        let chunk = job.chunks[index]
        let guide = job.guide ?? TranslationGuide()
        let configuredSourceLanguage = settings.sourceLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceLanguage = if job.workflow == .batch {
            batchGuide(guide, for: chunk, settings: settings).sourceLanguage
        } else {
            configuredSourceLanguage.caseInsensitiveCompare("auto") == .orderedSame ? guide.sourceLanguage : configuredSourceLanguage
        }
        let report = TranslationQuality.inspect(
            source: chunk.source,
            translation: translation,
            sourceLanguage: sourceLanguage,
            targetLanguage: settings.targetLanguage,
            glossary: PromptBuilder.relevantGlossary(in: chunk.source, guide: guide),
            previousTranslation: previousTranslation(for: chunk, in: job)
        )
        let attempt = TranslationAttempt(translation: translation, origin: .manualEdit, automaticChecks: report.findings, temperature: 0)
        job.chunks[index].attempts.append(attempt)
        job.chunks[index].explicitRetryPending = nil
        job.chunks[index].translationFailure = nil
        job.chunks[index].finalTranslation = translation
        job.chunks[index].reviewScore = nil
        job.chunks[index].needsHumanReview = false
        job.chunks[index].status = .done
        job.updatedAt = .now
        try await store.save(job)
        if job.workflow == .batch { await store.removeBatchCheckpoint(jobID: jobID, chunkID: chunk.id) }
        return job
    }

    public func retranslate(jobID: UUID, chunkIndex: Int, note: String) async throws -> TranslationJob {
        guard var job = try await store.loadJob(id: jobID), let index = job.chunks.firstIndex(where: { $0.index == chunkIndex }) else { throw TranslationPipelineError.missingJob }
        if !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            job.chunks[index].translationNotes.append("用户重译要求：\(note)")
        }
        job.chunks[index].status = .scouted
        if job.workflow == .batch { await store.removeBatchCheckpoint(jobID: jobID, chunkID: job.chunks[index].id) }
        job.chunks[index].translationFailure = nil
        job.chunks[index].explicitRetryPending = true
        job.chunks[index].retryCycleStartIndex = job.chunks[index].attempts.count
        job.chunks[index].needsHumanReview = false
        job.chunks[index].finalTranslation = ""
        job.chunks[index].reviewScore = nil
        job.status = .paused
        job.updatedAt = .now
        try await store.save(job)
        return job
    }

    private func generateGuide(for job: inout TranslationJob, settings: AppSettings, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws {
        let allText = job.sourceFiles.map(\.text).joined(separator: "\n\n")
        let sourceDigest = digest(job.sourceFiles.map { "\($0.name)\u{0}\($0.text)" }.joined(separator: "\u{0}"))
        var plannerConfiguration = [
            settings.provider.rawValue, settings.effectiveControllerModel, String(settings.controllerContext),
            settings.controllerReasoning, String(settings.controllerTemperature), settings.targetLanguage,
            settings.genre, settings.extraInstructions
        ]
        if settings.provider == .vllm { plannerConfiguration.append(client.baseURL) }
        let plannerSystem = settings.systemPrompt(for: .planner)
        if plannerSystem != SystemPromptRole.planner.defaultText { plannerConfiguration.append(plannerSystem) }
        let readEffort = settings.effectivePlannerReadReasoning
        let mergeEffort = settings.effectivePlannerMergeReasoning
        if readEffort != .standard || mergeEffort != .standard {
            plannerConfiguration += [readEffort.rawValue, mergeEffort.rawValue]
        }
        if settings.provider == .vllm {
            let readBudget = readEffort == .off ? 0 : max(0, settings.plannerReadThinkingTokens)
            let mergeBudget = mergeEffort == .off ? 0 : max(0, settings.plannerMergeThinkingTokens)
            if readBudget > 0 || mergeBudget > 0 { plannerConfiguration += [String(readBudget), String(mergeBudget)] }
        }
        let configurationDigest = digest(plannerConfiguration.joined(separator: "\u{0}"))
        var checkpoint = job.plannerCheckpoint
        if checkpoint?.sourceDigest != sourceDigest || checkpoint?.configurationDigest != configurationDigest {
            checkpoint = nil
        }
        try await ModelScheduler.prepare(role: "controller", settings: settings, client: client)
        let plan: TranslationGuide
        if checkpoint?.pendingDrafts != nil || (checkpoint == nil && settings.requestConcurrency > 1) {
            let windows = try independentPlannerWindows(for: job, settings: settings)
            if let saved = checkpoint, !Self.parallelCheckpointMatches(saved, windows: windows) {
                checkpoint = nil
            }
            if windows.count > 1 || checkpoint?.pendingDrafts != nil {
                let state = checkpoint ?? PlannerCheckpoint(
                    sourceDigest: sourceDigest, configurationDigest: configurationDigest, nextFileIndex: 0,
                    nextOffset: 0, mergedGuide: .init(), completedWindows: [], pendingDrafts: [:]
                )
                plan = try await refineParallelGuide(windows, checkpoint: state, job: &job, settings: settings, onEvent: onEvent)
            } else {
                plan = try await refineSequentialGuide(checkpoint, sourceDigest: sourceDigest, configurationDigest: configurationDigest,
                                                       job: &job, settings: settings, onEvent: onEvent)
            }
        } else {
            plan = try await refineSequentialGuide(checkpoint, sourceDigest: sourceDigest, configurationDigest: configurationDigest,
                                                   job: &job, settings: settings, onEvent: onEvent)
        }
        var finalGuide = plan
        let configuredLanguage = settings.sourceLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        if !configuredLanguage.isEmpty && configuredLanguage != "auto" {
            finalGuide.sourceLanguage = configuredLanguage
        } else if finalGuide.sourceLanguage.isEmpty || finalGuide.sourceLanguage == "auto" {
            finalGuide.sourceLanguage = detectLanguage(allText)
        }
        if finalGuide.genre.isEmpty { finalGuide.genre = settings.genre }
        if finalGuide.titleZh.isEmpty { finalGuide.titleZh = job.name }
        job.guide = finalGuide
        job.memory = emptyMemory
        try await store.save(job)
    }

    private func refineSequentialGuide(_ resume: PlannerCheckpoint?, sourceDigest: String, configurationDigest: String,
                                       job: inout TranslationJob, settings: AppSettings,
                                       onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> TranslationGuide {
        var checkpoint = resume
        var guide = checkpoint?.mergedGuide
        var completedWindows = checkpoint?.completedWindows ?? []
        let firstFile = min(max(0, checkpoint?.nextFileIndex ?? 0), job.sourceFiles.count)
        for fileIndex in firstFile..<job.sourceFiles.count {
            try Task.checkCancellation()
            let file = job.sourceFiles[fileIndex]
            let characters = Array(file.text)
            var offset = fileIndex == firstFile ? min(max(0, checkpoint?.nextOffset ?? 0), characters.count) : 0
            while offset < characters.count {
                try Task.checkCancellation()
                let windowIndex = completedWindows.count + 1
                let window = try plannerWindow(
                    fileIndex: fileIndex,
                    fileName: file.name,
                    characters: characters,
                    startOffset: offset,
                    existing: guide,
                    sections: (job.sections ?? []).filter { $0.fileIndex == fileIndex },
                    windowIndex: windowIndex,
                    settings: settings
                )
                let sectionLabel = window.sections.map(\.title).filter { !$0.isEmpty }.joined(separator: "、")
                onEvent(.activity(jobID: job.id, role: "主控", action: "通读并细化第 \(windowIndex) 个窗口 · \(file.name)\(sectionLabel.isEmpty ? "" : " · \(sectionLabel)" )"))
                let prompt = PromptBuilder.planner(
                    text: window.text,
                    windowIndex: windowIndex,
                    existing: guide,
                    settings: settings,
                    fileName: file.name,
                    sections: window.sections
                )
                let parsed = try await requestJSON(
                    TranslationGuide.self,
                    prompt: prompt,
                    model: settings.effectiveControllerModel,
                    temperature: settings.controllerTemperature,
                    maxTokens: window.outputReservation,
                    contextLength: settings.controllerContext,
                    reasoningEffort: settings.controllerReasoning,
                    plannerReasoning: settings.effectivePlannerReadReasoning,
                    thinkingTokenBudget: settings.plannerReadThinkingTokens,
                    schema: Schemas.guide,
                    jobID: job.id,
                    role: "主控",
                    validate: { Self.plannerValidationError($0) },
                    onEvent: onEvent
                )
                job.totalTokens += parsed.promptTokens + parsed.completionTokens
                job.controllerTokens += parsed.promptTokens + parsed.completionTokens
                let updatedGuide = mergeGuide(existing: guide, update: parsed.value, source: window.text, sectionIDs: Set(window.sections.map(\.id)))
                completedWindows.append(plannerEvidence(window))
                guide = updatedGuide
                let nextFile = window.endOffset == characters.count ? fileIndex + 1 : fileIndex
                let nextOffset = nextFile == fileIndex ? window.endOffset : 0
                checkpoint = PlannerCheckpoint(
                    sourceDigest: sourceDigest,
                    configurationDigest: configurationDigest,
                    nextFileIndex: nextFile,
                    nextOffset: nextOffset,
                    mergedGuide: updatedGuide,
                    completedWindows: completedWindows
                )
                job.plannerCheckpoint = checkpoint
                storeAgentSnapshot(
                    AgentOutputSnapshot(role: "planner", windowIndex: windowIndex, rawJSON: parsed.rawJSON, structuredJSON: parsed.structuredJSON),
                    in: &job
                )
                job.updatedAt = .now
                try await store.save(job)
                onEvent(.snapshot(jobID: job.id, role: "主控"))
                offset = window.endOffset
            }
        }
        guard let guide else { throw TranslationPipelineError.missingGuide }
        return guide
    }

    private func independentPlannerWindows(for job: TranslationJob, settings: AppSettings) throws -> [PlannerWindow] {
        var windows: [PlannerWindow] = []
        for (fileIndex, file) in job.sourceFiles.enumerated() {
            let characters = Array(file.text)
            let sections = (job.sections ?? []).filter { $0.fileIndex == fileIndex }
            var offset = 0
            while offset < characters.count {
                try Task.checkCancellation()
                let window = try plannerWindow(fileIndex: fileIndex, fileName: file.name, characters: characters,
                                               startOffset: offset, existing: nil, sections: sections,
                                               windowIndex: windows.count + 1, settings: settings, independent: true)
                windows.append(window)
                offset = window.endOffset
            }
        }
        return windows
    }

    private func refineParallelGuide(_ windows: [PlannerWindow], checkpoint: PlannerCheckpoint,
                                     job: inout TranslationJob, settings: AppSettings,
                                     onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> TranslationGuide {
        var state = checkpoint
        while state.completedWindows.count < windows.count {
            try Task.checkCancellation()
            let start = state.completedWindows.count
            let end = start + min(settings.requestConcurrency, windows.count - start)
            let batch = start..<end
            try await readPlannerBatch(batch, windows: windows, state: &state, job: &job, settings: settings, onEvent: onEvent)
            try await mergePlannerBatch(batch, windows: windows, state: &state, job: &job, settings: settings, onEvent: onEvent)
        }
        return state.mergedGuide
    }

    private func readPlannerBatch(_ batch: Range<Int>, windows: [PlannerWindow], state: inout PlannerCheckpoint,
                                  job: inout TranslationJob, settings: AppSettings,
                                  onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws {
        let jobID = job.id
        let role = "大纲初读"
        typealias DraftResult = (index: Int, guide: TranslationGuide, snapshot: AgentOutputSnapshot, tokens: Int)
        try await withThrowingTaskGroup(of: DraftResult.self) { group in
            for index in batch where state.pendingDrafts?[index] == nil {
                let window = windows[index]
                group.addTask {
                    try Task.checkCancellation()
                    onEvent(.activity(jobID: jobID, role: role, action: "通读第 \(index + 1) 个窗口 · \(window.fileName)", chunkIndex: index))
                    defer { onEvent(.streamFinished(jobID: jobID, role: role, chunkIndex: index)) }
                    let prompt = PromptBuilder.planner(text: window.text, windowIndex: index + 1, existing: nil, settings: settings,
                                                       fileName: window.fileName, sections: window.sections, independent: true)
                    let result = try await requestJSON(
                        TranslationGuide.self, prompt: prompt, model: settings.effectiveControllerModel,
                        temperature: settings.controllerTemperature, maxTokens: window.outputReservation,
                        contextLength: settings.controllerContext, reasoningEffort: settings.controllerReasoning,
                        plannerReasoning: settings.effectivePlannerReadReasoning, thinkingTokenBudget: settings.plannerReadThinkingTokens,
                        schema: Schemas.guide, jobID: jobID,
                        role: role, chunkIndex: index, validate: Self.plannerValidationError, onEvent: onEvent
                    )
                    let guide = mergeGuide(existing: nil, update: result.value, source: window.text, sectionIDs: Set(window.sections.map(\.id)))
                    let snapshot = AgentOutputSnapshot(role: "plannerDraft", chunkIndex: index, windowIndex: index + 1,
                                                       rawJSON: result.rawJSON, structuredJSON: result.structuredJSON)
                    return (index, guide, snapshot, result.promptTokens + result.completionTokens)
                }
            }
            var failure: Error?
            while let outcome = await group.nextResult() {
                switch outcome {
                case .success(let draft):
                    state.pendingDrafts?[draft.index] = draft.guide
                    job.totalTokens += draft.tokens
                    job.controllerTokens += draft.tokens
                    job.plannerCheckpoint = state
                    job.updatedAt = .now
                    try await store.save(job)
                    onEvent(.snapshot(jobID: jobID, role: role, chunkOutput: draft.snapshot))
                case .failure(let error):
                    if failure == nil { failure = error }
                    group.cancelAll()
                }
            }
            try Task.checkCancellation()
            if let failure { throw failure }
        }
    }

    private func mergePlannerBatch(_ batch: Range<Int>, windows: [PlannerWindow], state: inout PlannerCheckpoint,
                                   job: inout TranslationJob, settings: AppSettings,
                                   onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws {
        var start = batch.lowerBound
        while start < batch.upperBound {
            try Task.checkCancellation()
            let previous = state.completedWindows.isEmpty ? nil : state.mergedGuide
            let reservation = windows[start].outputReservation
            var end = batch.upperBound
            var selected: (prompt: ChatPrompt, includesGuidance: Bool)?
            while end > start {
                let drafts = try (start..<end).map { index in
                    guard let draft = state.pendingDrafts?[index] else { throw TranslationPipelineError.missingGuide }
                    return (index: index, fileName: windows[index].fileName, guide: draft)
                }
                let evidence = plannerConflictEvidence(previous: previous, drafts: drafts, windows: windows)
                let detailed = PromptBuilder.plannerMerge(
                    previous: previous, drafts: drafts, conflictEvidence: evidence, includeDetails: true, settings: settings
                )
                let compact = PromptBuilder.plannerMerge(previous: previous, drafts: drafts, includeDetails: false, settings: settings)
                selected = [(detailed, true), (compact, false)].first {
                    plannerPromptFits($0.0, reservation: reservation, context: settings.controllerContext)
                }
                if selected != nil { break }
                end -= 1
            }
            guard let selected else { throw TranslationPipelineError.plannerContextExceeded }
            let jobID = job.id
            onEvent(.activity(jobID: jobID, role: "主控", action: "按原文顺序合并大纲 · 窗口 \(start + 1)–\(end)"))
            let result = try await requestJSON(
                TranslationGuide.self, prompt: selected.prompt, model: settings.effectiveControllerModel,
                temperature: settings.controllerTemperature, maxTokens: reservation,
                contextLength: settings.controllerContext, reasoningEffort: settings.controllerReasoning,
                plannerReasoning: settings.effectivePlannerMergeReasoning, thinkingTokenBudget: settings.plannerMergeThinkingTokens,
                schema: Schemas.guideMerge, jobID: jobID,
                role: "主控", validate: Self.plannerValidationError, onEvent: onEvent
            )
            var merged = previous ?? TranslationGuide()
            var lockedNames: [String: String] = [:]
            lockPlannerNames(in: &merged, to: &lockedNames)
            for index in start..<end {
                let window = windows[index]
                guard var draft = state.pendingDrafts?.removeValue(forKey: index) else { throw TranslationPipelineError.missingGuide }
                lockPlannerNames(in: &draft, to: &lockedNames)
                merged = mergeGuide(existing: merged, update: draft, source: window.text, sectionIDs: Set(window.sections.map(\.id)))
                state.completedWindows.append(plannerEvidence(window))
            }
            let synthesis = result.value
            merged.titleZh = firstNonempty(previous?.titleZh ?? "", synthesis.titleZh)
            if !synthesis.sourceLanguage.isEmpty { merged.sourceLanguage = synthesis.sourceLanguage }
            if !synthesis.genre.isEmpty { merged.genre = synthesis.genre }
            if !synthesis.synopsis.isEmpty { merged.synopsis = String(synthesis.synopsis.prefix(300)) }
            if selected.includesGuidance {
                merged.style = synthesis.style
                merged.rules = synthesis.rules
            }
            let earlierLinks = previous?.characters ?? []
            let newLinks = selected.includesGuidance ? synthesis.characters : []
            reconcilePlannerAliases(earlierLinks + newLinks, in: &merged, lockedNames: lockedNames) { name in
                (start..<end).contains { containsSource(name, in: windows[$0].text) }
            }
            lockPlannerNames(in: &merged, to: &lockedNames)
            state.mergedGuide = merged
            state.nextFileIndex = end < windows.count ? windows[end].fileIndex : job.sourceFiles.count
            state.nextOffset = end < windows.count ? windows[end].startOffset : 0
            job.plannerCheckpoint = state
            job.totalTokens += result.promptTokens + result.completionTokens
            job.controllerTokens += result.promptTokens + result.completionTokens
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            storeAgentSnapshot(AgentOutputSnapshot(role: "planner", windowIndex: end, rawJSON: result.rawJSON,
                                                   structuredJSON: String(decoding: try encoder.encode(merged), as: UTF8.self)), in: &job)
            job.updatedAt = .now
            try await store.save(job)
            onEvent(.snapshot(jobID: jobID, role: "主控"))
            start = end
        }
    }

    private func reconcilePlannerAliases(_ links: [CharacterEntry], in guide: inout TranslationGuide,
                                         lockedNames: [String: String], hasSourceEvidence: (String) -> Bool) {
        for link in links {
            let primaryName = link.source.lowercased()
            for var alias in link.aliases {
                let name = alias.source.lowercased()
                guard !name.isEmpty, primaryName != name,
                      let primaryIndex = guide.characters.firstIndex(where: { $0.source.lowercased() == primaryName }),
                      lockedNames[name] != nil || hasSourceEvidence(alias.source) else { continue }
                let otherOwner = guide.characters.indices.contains { index in
                    index != primaryIndex && guide.characters[index].aliases.contains { $0.source.lowercased() == name }
                }
                guard !otherOwner else { continue }
                alias.target = lockedNames[name] ?? alias.target
                guard !alias.target.isEmpty else { continue }

                var primary = guide.characters[primaryIndex]
                if !primary.aliases.contains(where: { $0.source.lowercased() == name }) {
                    primary.aliases.append(alias)
                }
                let duplicateIndex = guide.characters.firstIndex { $0.source.lowercased() == name }
                if let duplicateIndex {
                    let duplicate = guide.characters[duplicateIndex]
                    primary.role = mergeDistinctText(primary.role, duplicate.role)
                    primary.voice = mergeDistinctText(primary.voice, duplicate.voice)
                    if primary.gender == "未知" { primary.gender = duplicate.gender }
                    for alternate in duplicate.aliases {
                        let key = alternate.source.lowercased()
                        if key != primaryName && !primary.aliases.contains(where: { $0.source.lowercased() == key }) {
                            primary.aliases.append(alternate)
                        }
                    }
                }
                guide.characters[primaryIndex] = primary
                if let duplicateIndex { guide.characters.remove(at: duplicateIndex) }
            }
        }
    }

    private func lockPlannerNames(in guide: inout TranslationGuide, to names: inout [String: String]) {
        func target(for source: String, proposed: String) -> String {
            let key = source.lowercased()
            if let locked = names[key] { return locked }
            if !proposed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { names[key] = proposed }
            return proposed
        }
        for index in guide.characters.indices {
            var character = guide.characters[index]
            character.target = target(for: character.source, proposed: character.target)
            for offset in character.aliases.indices {
                let alias = character.aliases[offset]
                character.aliases[offset].target = target(for: alias.source, proposed: alias.target)
            }
            guide.characters[index] = character
        }
        for index in guide.terms.indices {
            let term = guide.terms[index]
            guide.terms[index].target = target(for: term.source, proposed: term.target)
        }
    }

    private func plannerConflictEvidence(previous: TranslationGuide?, drafts: [(index: Int, fileName: String, guide: TranslationGuide)],
                                         windows: [PlannerWindow]) -> [String] {
        func names(_ guide: TranslationGuide) -> [(source: String, target: String)] {
            guide.characters.flatMap { [($0.source, $0.target)] + $0.aliases.map { ($0.source, $0.target) } }
                + guide.terms.map { ($0.source, $0.target) }
        }
        var locked: [String: String] = [:]
        for name in previous.map(names) ?? [] where !name.target.isEmpty {
            let key = name.source.lowercased()
            if locked[key] == nil { locked[key] = name.target }
        }
        var evidence: [String] = []
        for draft in drafts {
            let text = windows[draft.index].text
            for name in names(draft.guide) where !name.target.isEmpty {
                let key = name.source.lowercased()
                guard let known = locked[key] else {
                    locked[key] = name.target
                    continue
                }
                guard known != name.target, let span = text.range(of: name.source, options: .caseInsensitive) else { continue }
                let start = text.index(span.lowerBound, offsetBy: -35, limitedBy: text.startIndex) ?? text.startIndex
                let end = text.index(span.upperBound, offsetBy: 35, limitedBy: text.endIndex) ?? text.endIndex
                evidence.append("窗口 \(draft.index + 1) · \(name.source)（已定：\(known)，本次：\(name.target)）\(text[start..<end])")
                if evidence.count == 8 { return evidence }
            }
        }
        return evidence
    }

    private static func parallelCheckpointMatches(_ checkpoint: PlannerCheckpoint, windows: [PlannerWindow]) -> Bool {
        guard checkpoint.completedWindows.count <= windows.count else { return false }
        for (index, evidence) in checkpoint.completedWindows.enumerated() {
            let window = windows[index]
            if window.fileIndex != evidence.fileIndex || window.startOffset != evidence.startOffset || window.endOffset != evidence.endOffset {
                return false
            }
        }
        return true
    }

    private func plannerEvidence(_ window: PlannerWindow) -> PlannerWindowEvidence {
        PlannerWindowEvidence(id: "\(window.fileIndex):\(window.startOffset)-\(window.endOffset)", fileIndex: window.fileIndex,
                              fileName: window.fileName, startOffset: window.startOffset, endOffset: window.endOffset,
                              sectionIDs: window.sections.map(\.id), sourceDigest: digest(window.text))
    }

    private func plannerPromptFits(_ prompt: ChatPrompt, reservation: Int, context: Int) -> Bool {
        estimateTokens(prompt.system + "\n" + prompt.user) + reservation + 256 <= context
    }

    private func plannerWindow(fileIndex: Int, fileName: String, characters: [Character], startOffset: Int, existing: TranslationGuide?, sections: [DocumentSection], windowIndex: Int, settings: AppSettings, independent: Bool = false) throws -> PlannerWindow {
        guard settings.controllerContext >= 1_024 else { throw TranslationPipelineError.plannerContextExceeded }
        let outputReservation = min(8_000, max(1_024, settings.controllerContext / 4))
        let remainingCharacters = characters.count - startOffset
        var endOffset = startOffset + min(remainingCharacters, settings.controllerContext / 2)
        var windowSections: [DocumentSection] = []
        for _ in 0..<64 {
            windowSections = sections.filter { $0.isExplicit && $0.startOffset < endOffset && $0.endOffset > startOffset }
            let emptyPrompt = PromptBuilder.planner(text: "", windowIndex: windowIndex, existing: existing, settings: settings, fileName: fileName, sections: windowSections, independent: independent)
            let fixedTokens = estimateTokens(emptyPrompt.system + "\n" + emptyPrompt.user)
            let sourceBudget = settings.controllerContext - fixedTokens - outputReservation - 512
            if sourceBudget <= 0 {
                guard endOffset - startOffset > 1 else { throw TranslationPipelineError.plannerContextExceeded }
                endOffset = startOffset + max(1, (endOffset - startOffset) / 2)
                continue
            }
            let candidateEnd = startOffset + min(remainingCharacters, sourceBudget)
            if candidateEnd >= endOffset { break }
            guard candidateEnd > startOffset else { throw TranslationPipelineError.plannerContextExceeded }
            endOffset = candidateEnd
        }
        guard endOffset > startOffset else { throw TranslationPipelineError.plannerContextExceeded }
        let lowerBoundary = startOffset + max(1, (endOffset - startOffset) * 3 / 4)
        if lowerBoundary < endOffset, let newline = (lowerBoundary..<endOffset).last(where: { characters[$0] == "\n" }) {
            endOffset = newline + 1
        }
        windowSections = sections.filter { $0.isExplicit && $0.startOffset < endOffset && $0.endOffset > startOffset }
        let text = String(characters[startOffset..<endOffset])
        let prompt = PromptBuilder.planner(text: text, windowIndex: windowIndex, existing: existing, settings: settings, fileName: fileName, sections: windowSections, independent: independent)
        guard plannerPromptFits(prompt, reservation: outputReservation, context: settings.controllerContext) else { throw TranslationPipelineError.plannerContextExceeded }
        return PlannerWindow(text: text, fileIndex: fileIndex, fileName: fileName, startOffset: startOffset, endOffset: endOffset, sections: windowSections, outputReservation: outputReservation)
    }

    private func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func storeAgentSnapshot(_ snapshot: AgentOutputSnapshot, in job: inout TranslationJob) {
        var snapshots = job.agentOutputSnapshots ?? []
        snapshots.removeAll { $0.role == snapshot.role }
        snapshots.append(snapshot)
        job.agentOutputSnapshots = snapshots
    }

    private func scout(batch: [Int], job: inout TranslationJob, settings: AppSettings, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws {
        guard job.guide != nil else { throw TranslationPipelineError.missingGuide }
        let needsScout = batch.filter { job.chunks[$0].status == .pending }
        guard !needsScout.isEmpty else { return }
        try await ModelScheduler.prepare(role: "controller", settings: settings, client: client)
        for index in needsScout {
            try Task.checkCancellation()
            var chunk = job.chunks[index]
            guard let guide = job.guide else { throw TranslationPipelineError.missingGuide }
            chunk.memoryBefore = job.memory
            onEvent(.activity(jobID: job.id, role: "主控", action: "预读第 \(chunk.index + 1)/\(job.chunks.count) 个片段"))
            let prompt = PromptBuilder.scout(chunk: chunk, index: chunk.index + 1, total: job.chunks.count, guide: guide, memory: job.memory, settings: settings)
            let parsed = try await requestJSON(
                ScoutResult.self,
                prompt: prompt,
                model: settings.effectiveControllerModel,
                temperature: settings.controllerTemperature,
                maxTokens: 3_000 + settings.memoryMaxCharacters * 2,
                contextLength: settings.controllerContext,
                reasoningEffort: settings.controllerReasoning,
                plannerReasoning: settings.controllerModelReasoning,
                schema: Schemas.scout(summaryLimit: settings.summaryMaxCharacters, memoryLimit: settings.memoryMaxCharacters),
                jobID: job.id,
                role: "预读",
                onEvent: onEvent
            )
            job.totalTokens += parsed.promptTokens + parsed.completionTokens
            job.controllerTokens += parsed.promptTokens + parsed.completionTokens
            let result = parsed.value
            chunk.summary = String(result.summary.prefix(settings.summaryMaxCharacters))
            storeAgentSnapshot(AgentOutputSnapshot(role: "scout", chunkIndex: chunk.index, rawJSON: parsed.rawJSON, structuredJSON: parsed.structuredJSON), in: &job)
            chunk.translationNotes = Array(result.translationNotes.prefix(3)).map { String($0.prefix(60)) }
            chunk.status = .scouted
            job.chunks[index] = chunk
            mergeNewTerms(result.newTerms, source: chunk.source, into: &job)
            let memory = result.memory.count >= 40 ? result.memory : job.memory
            let bounded = try await boundedMemory(memory, oldMemory: job.memory, settings: settings, jobID: job.id, onEvent: onEvent)
            job.memory = bounded.text
            job.totalTokens += bounded.promptTokens + bounded.completionTokens
            job.controllerTokens += bounded.promptTokens + bounded.completionTokens
            job.memoryHistory.append(MemorySnapshot(afterChunk: chunk.index, text: job.memory))
            job.updatedAt = .now
            try await store.save(job)
            onEvent(.snapshot(jobID: job.id, role: "预读"))
            onEvent(.chunk(jobID: job.id, chunkIndex: chunk.index))
        }
    }

    private func translateAndReview(batch: [Int], job: inout TranslationJob, settings: AppSettings, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws {
        var remaining = batch.filter { [.scouted, .translated, .reviewed].contains(job.chunks[$0].status) }
        while !remaining.isEmpty {
            try Task.checkCancellation()
            let requiringTranslation = remaining.filter {
                let chunk = job.chunks[$0]
                return chunk.explicitRetryPending == true || chunk.latestAttempt?.review != nil || chunk.attempts.isEmpty
            }
            if !requiringTranslation.isEmpty {
                try await ModelScheduler.prepare(role: "translator", settings: settings, client: client)
                try await translateChunks(requiringTranslation, job: &job, settings: settings, onEvent: onEvent)
            }
            if remaining.contains(where: {
                guard let draft = job.chunks[$0].latestAttempt else { return false }
                return job.chunks[$0].status != .flagged && draft.review == nil
            }) {
                if job.workflow == .outline || settings.batchModelReview {
                    try await ModelScheduler.prepare(role: "controller", settings: settings, client: client)
                }
                try await reviewChunks(remaining, job: &job, settings: settings, onEvent: onEvent)
            }
            remaining = remaining.filter { job.chunks[$0].status == .scouted }
        }
    }

    private struct ChunkTranslation: Sendable {
        let attempt: TranslationAttempt
        let tokens: Int
    }

    private enum ChunkTranslationResult: Sendable {
        case draft(ChunkTranslation)
        case incomplete(BatchCoverageFailure)
    }

    private func translateChunks(_ indices: [Int], job: inout TranslationJob, settings: AppSettings, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws {
        let guide = job.guide ?? TranslationGuide()
        let direct = job.workflow == .batch
        let jobID = job.id
        let total = job.chunks.count
        try await withThrowingTaskGroup(of: (Int, ChunkTranslationResult).self) { group in
            var pending = indices
            var activeLanes: Set<Int> = []
            var failure: Error?
            while true {
                if Task.isCancelled || failure != nil { group.cancelAll() }
                let activeBeforeScheduling = activeLanes.count
                // Outline mode reads the preceding draft. Direct batches only read source context.
                while !Task.isCancelled, failure == nil, activeLanes.count < settings.requestConcurrency,
                      let offset = pending.firstIndex(where: { !activeLanes.contains(direct ? $0 : job.chunks[$0].fileIndex) }) {
                    let index = pending.remove(at: offset)
                    let chunk = job.chunks[index]
                    let previous = direct ? "" : previousTranslation(for: chunk, in: job)
                    let chunkGuide = direct ? batchGuide(guide, for: chunk, settings: settings) : guide
                    activeLanes.insert(direct ? index : chunk.fileIndex)
                    job.chunks[index].status = .translating
                    group.addTask {
                        do {
                            let draft = try await translateChunk(chunk, previous: previous, guide: chunkGuide, total: total,
                                settings: settings, jobID: jobID, direct: direct, onEvent: onEvent)
                            return (index, .draft(draft))
                        } catch let failure as BatchCoverageFailure {
                            return (index, .incomplete(failure))
                        }
                    }
                }
                if !direct, activeLanes.count > activeBeforeScheduling { try await store.save(job) }
                // Even on pause, persist successful results that were already in flight.
                guard let outcome = await group.nextResult() else { break }
                guard case .success(let (index, result)) = outcome else {
                    if case .failure(let error) = outcome, failure == nil { failure = error }
                    continue
                }
                let previousOutput = job.chunks[index].finalTranslation
                job.chunks[index].explicitRetryPending = nil
                switch result {
                case .draft(let draft):
                    job.totalTokens += draft.tokens
                    job.translatorTokens += draft.tokens
                    job.chunks[index].attempts.append(draft.attempt)
                    job.chunks[index].translationFailure = nil
                    job.chunks[index].status = .translated
                    if direct && !settings.batchModelReview {
                        let chunk = job.chunks[index]
                        let report = qualityReport(chunk, attempt: draft.attempt, previous: "",
                            guide: batchGuide(guide, for: chunk, settings: settings), settings: settings)
                        applyBatchQuality(TranslationQuality.fallbackReview(for: report), to: &job.chunks[index], settings: settings)
                    }
                case .incomplete(let failure):
                    job.totalTokens += failure.tokens
                    job.translatorTokens += failure.tokens
                    let message = failure.localizedDescription
                    job.chunks[index].translationFailure = message
                    job.chunks[index].status = .flagged
                    job.chunks[index].needsHumanReview = true
                    onEvent(.log(jobID: jobID, message: message))
                }
                job.updatedAt = .now
                if direct {
                    try await store.saveBatchProgress(job, at: index, outputChanged: previousOutput != job.chunks[index].finalTranslation)
                    if case .draft = result {
                        await store.removeBatchCheckpoint(jobID: jobID, chunkID: job.chunks[index].id)
                    }
                } else {
                    try await store.save(job)
                }
                activeLanes.remove(direct ? index : job.chunks[index].fileIndex)
                onEvent(.chunk(jobID: jobID, chunkIndex: job.chunks[index].index))
            }
            try Task.checkCancellation()
            if let failure { throw failure }
        }
    }

    private func translateChunk(_ chunk: TranslationChunk, previous: String, guide: TranslationGuide, total: Int,
                                settings: AppSettings, jobID: UUID, direct: Bool,
                                onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> ChunkTranslation {
        try Task.checkCancellation()
        let cycleStart = min(chunk.attempts.count, max(0, chunk.retryCycleStartIndex ?? 0))
        let attemptNumber = max(1, chunk.attempts.count - cycleStart + 1)
        let temperature = attemptNumber >= 3 ? 0.3 : settings.translatorTemperature
        let revisions = chunk.latestAttempt?.review?.revisionInstructions ?? []
        let role = "翻译模型"
        onEvent(.activity(jobID: jobID, role: role, action: "翻译第 \(chunk.index + 1)/\(total) 个片段（第\(attemptNumber)次）", chunkIndex: chunk.index))
        defer { onEvent(.streamFinished(jobID: jobID, role: role, chunkIndex: chunk.index)) }

        let splitForRetry = attemptNumber >= 3
            && chunk.latestAttempt?.review?.automaticChecks.contains(where: \.hard) == true
            && chunk.source.count > 2_500
        if direct {
            return try await translateBatch(chunk, guide: guide, settings: settings, temperature: temperature,
                maxBatchCharacters: splitForRetry ? 2_500 : nil, revisions: revisions, jobID: jobID, onEvent: onEvent)
        }
        if splitForRetry {
            onEvent(.log(jobID: jobID, message: "第\(chunk.index + 1)段连续出现硬伤，降级为约2500字分段翻译"))
        }
        if settings.sentenceAlignedTranslation {
            return try await translateAlignedChunk(
                chunk, previous: previous, guide: guide, settings: settings, temperature: temperature,
                maxBatchCharacters: splitForRetry ? 2_500 : nil, revisions: revisions, jobID: jobID, onEvent: onEvent
            )
        }
        if splitForRetry {
            let result = try await translateInParts(chunk, guide: guide, previousTranslation: previous, settings: settings,
                                                    jobID: jobID, revisionInstructions: revisions, onEvent: onEvent)
            return ChunkTranslation(attempt: TranslationAttempt(translation: result.text, temperature: temperature, finishReason: result.finishReason),
                                    tokens: result.promptTokens + result.completionTokens)
        }
        let prompt = PromptBuilder.translator(chunk: chunk, previousTranslation: previous, guide: guide,
                                              settings: settings, revisionInstructions: revisions)
        let response = try await requestText(
            model: settings.effectiveTranslatorModel,
            prompt: prompt,
            temperature: temperature,
            maxTokens: settings.provider == .vllm ? nil : TranslationOutputBudget.maxTokens(source: chunk.source, provider: settings.provider),
            contextLength: settings.effectiveTranslatorContext,
            reasoningEffort: "none",
            modelReasoning: settings.translatorModelReasoning,
            jobID: jobID, role: role, chunkIndex: chunk.index, onEvent: onEvent
        )
        let attempt = TranslationAttempt(translation: response.content.trimmingCharacters(in: .whitespacesAndNewlines),
                                         temperature: temperature, finishReason: response.finishReason)
        return ChunkTranslation(attempt: attempt, tokens: response.promptTokens + response.completionTokens)
    }

    private func translateAlignedChunk(
        _ chunk: TranslationChunk, previous: String, guide: TranslationGuide, settings: AppSettings, temperature: Double,
        maxBatchCharacters: Int?, revisions: [String], jobID: UUID, onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> ChunkTranslation {
        let plan = AlignedSentencePlan(source: chunk.source, language: settings.sourceLanguage == "auto" ? guide.sourceLanguage : settings.sourceLanguage)
        guard !plan.sentences.isEmpty else { throw TranslationPipelineError.noSourceText }
        var batches = plan.batches(maxCharacters: maxBatchCharacters).map { (sentences: $0, canSplit: true) }
        var entries: [AlignedSentencePlan.Response.Entry] = []
        var tokens = 0
        var previousTranslation = previous
        var index = 0
        while index < batches.count {
            try Task.checkCancellation()
            let (sentences, canSplit) = batches[index]
            var context = chunk
            if index > 0 {
                context.previousTail = String(batches[index - 1].sentences.map(\.source).joined().suffix(settings.contextCharacters))
            }
            if index + 1 < batches.count {
                context.nextHead = String(batches[index + 1].sentences.map(\.source).joined().prefix(settings.contextCharacters))
            }
            context.source = sentences.map(\.source).joined(separator: "\n")
            let prompt = PromptBuilder.translator(
                chunk: context, previousTranslation: previousTranslation, guide: guide, settings: settings,
                revisionInstructions: revisions, alignedSentences: sentences
            )
            do {
                let response = try await requestJSON(
                    AlignedSentencePlan.Response.self, prompt: prompt, model: settings.effectiveTranslatorModel,
                    temperature: temperature, maxTokens: TranslationOutputBudget.maxTokens(source: context.source, provider: settings.provider) + 16 * sentences.count,
                    contextLength: settings.effectiveTranslatorContext, reasoningEffort: "none", plannerReasoning: settings.translatorModelReasoning,
                    schema: Schemas.alignedTranslation(sentenceCount: sentences.count), jobID: jobID, role: "翻译模型",
                    chunkIndex: chunk.index, validate: { AlignedSentencePlan.validationError(for: $0, expected: sentences) }, onEvent: onEvent
                )
                entries.append(contentsOf: response.value.sentences)
                previousTranslation = response.value.sentences.max { $0.id < $1.id }?.translation ?? previousTranslation
                tokens += response.promptTokens + response.completionTokens
                index += 1
            } catch let failure as StructuredRequestFailure where canSplit && sentences.count > 1 {
                // Split each original batch at most once so a broken model cannot amplify requests indefinitely.
                let midpoint = sentences.count / 2
                batches.replaceSubrange(index...index, with: [
                    (sentences: Array(sentences[..<midpoint]), canSplit: false),
                    (sentences: Array(sentences[midpoint...]), canSplit: false)
                ])
                tokens += failure.tokens
                let message = "第 \(chunk.index + 1) 个片段连续未通过逐句校验，改为 \(midpoint) 句和 \(sentences.count - midpoint) 句两批重试。"
                onEvent(.log(jobID: jobID, message: message))
                onEvent(.streamReset(jobID: jobID, role: "翻译模型", chunkIndex: chunk.index, message: message))
            }
        }
        let result = plan.assemble(.init(sentences: entries))
        var attempt = TranslationAttempt(translation: result.text, temperature: temperature)
        attempt.sentencePairs = result.pairs
        return ChunkTranslation(attempt: attempt, tokens: tokens)
    }

    private struct BatchCoverageFailure: LocalizedError {
        let chunkIndex: Int
        let missingIDs: [Int]
        let tokens: Int
        let reason: String?

        var errorDescription: String? {
            let ids = missingIDs.prefix(8).map(String.init).joined(separator: "、")
            let more = missingIDs.count > 8 ? "等 \(missingIDs.count) 句" : ""
            let coverage = "第 \(chunkIndex + 1) 段补译后仍缺少句子 \(ids)\(more)。"
            return reason.map { coverage + " " + $0 } ?? coverage
        }
    }

    private func batchGuide(_ guide: TranslationGuide, for chunk: TranslationChunk, settings: AppSettings) -> TranslationGuide {
        var result = guide
        let configured = settings.sourceLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = guide.sourceLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        result.sourceLanguage = [configured, saved].first { !$0.isEmpty && $0.caseInsensitiveCompare("auto") != .orderedSame }
            ?? detectLanguage(chunk.source)
        return result
    }

    private func translateBatch(
        _ chunk: TranslationChunk, guide: TranslationGuide, settings: AppSettings, temperature: Double,
        maxBatchCharacters: Int?, revisions: [String], jobID: UUID, onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> ChunkTranslation {
        let plan = AlignedSentencePlan(source: chunk.source, language: guide.sourceLanguage)
        guard !plan.sentences.isEmpty else { throw TranslationPipelineError.noSourceText }
        let role = "翻译模型"
        let reference = PromptBuilder.translator(chunk: chunk, previousTranslation: "", guide: guide, settings: settings,
            revisionInstructions: revisions, alignedSentences: plan.sentences, independent: true)
        let checkpointDigest = digest([
            chunk.latestAttempt?.id.uuidString ?? "", String(settings.contextCharacters), reference.system, reference.user
        ].joined(separator: "\u{0}"))
        var accepted: [Int: AlignedSentencePlan.Response.Entry] = [:]
        if let checkpoint = await store.loadBatchCheckpoint(jobID: jobID, chunkID: chunk.id),
           checkpoint.digest == checkpointDigest {
            for entry in checkpoint.entries { accepted[entry.id] = entry }
        }
        var pending = plan.batches(maxCharacters: maxBatchCharacters)
            .map { $0.filter { accepted[$0.id] == nil } }.filter { !$0.isEmpty }
        var tokens = 0
        var lastFailure: String?
        var contextLimit = max(0, settings.contextCharacters)
        for round in 0..<3 {
            var next: [[AlignedSentencePlan.Sentence]] = []
            for sentences in pending {
                try Task.checkCancellation()
                var input = chunk
                input.source = sentences.map(\.source).joined(separator: "\n")
                let sourceStart = sentences[0].id - 1
                let sourceEnd = sentences[sentences.count - 1].id
                // Keep local source context on each side of the requested range, including shortened retries.
                let before = plan.sentences[..<sourceStart].reversed().lazy.map(\.source).prefix(3).reversed()
                let after = plan.sentences[sourceEnd...].prefix(3).map(\.source)
                input.previousTail = String(([chunk.previousTail] + before).joined(separator: "\n").suffix(contextLimit))
                input.nextHead = String((after + [chunk.nextHead]).joined(separator: "\n").prefix(contextLimit))
                let prompt = PromptBuilder.translator(chunk: input, previousTranslation: "", guide: guide, settings: settings,
                    revisionInstructions: revisions, alignedSentences: sentences, independent: true)
                let expectedIDs = Set(sentences.map(\.id))
                let response: AlignedSentencePlan.Response
                do {
                    let result = try await requestJSON(
                        AlignedSentencePlan.Response.self, prompt: prompt, model: settings.effectiveTranslatorModel,
                        temperature: temperature, maxTokens: TranslationOutputBudget.maxTokens(source: input.source, provider: settings.provider) + 16 * sentences.count,
                        contextLength: settings.effectiveTranslatorContext, reasoningEffort: "none", plannerReasoning: settings.translatorModelReasoning,
                        schema: Schemas.alignedTranslation(sentenceCount: sentences.count, allowsPartial: true), jobID: jobID, role: role,
                        chunkIndex: chunk.index, recoverEmptyCompletion: true,
                        validate: { $0.batchStructureError(expectedIDs: expectedIDs) }, onEvent: onEvent
                    )
                    tokens += result.promptTokens + result.completionTokens
                    response = result.value
                } catch let failure as StructuredRequestFailure {
                    tokens += failure.tokens
                    lastFailure = "模型未返回可校验的编号译文。"
                    response = .init(sentences: [])
                } catch LMStudioError.insufficientContext(let required, let available) {
                    contextLimit = 0
                    let message = "第 \(chunk.index + 1) 段当前批次需要约 \(required) tokens，可用上下文为 \(available) tokens。"
                    onEvent(.log(jobID: jobID, message: message))
                    lastFailure = message
                    response = .init(sentences: [])
                } catch LMStudioError.providerContextExceeded {
                    contextLimit = 0
                    lastFailure = "模型服务报告本批输入超出实际上下文。"
                    response = .init(sentences: [])
                } catch where isRecoverableGenerationError(error) {
                    let missing = plan.sentences.map(\.id).filter { accepted[$0] == nil }
                    throw BatchCoverageFailure(chunkIndex: chunk.index, missingIDs: missing, tokens: tokens,
                        reason: WorkspaceDiaryStore.redact(error.localizedDescription))
                }
                let entries = response.usableBatchEntries
                if !entries.isEmpty {
                    for entry in entries { accepted[entry.id] = entry }
                    // Save this response independently of the other in-flight fragments and later supplements.
                    try await store.saveBatchCheckpoint(.init(digest: checkpointDigest, entries: Array(accepted.values)),
                        jobID: jobID, chunkID: chunk.id)
                }
                let missing = sentences.filter { accepted[$0.id] == nil }
                guard !missing.isEmpty, round < 2 else { continue }
                if round == 0, missing.count < sentences.count {
                    next.append(missing)
                } else if missing.count > 1 {
                    let midpoint = missing.count / 2
                    next.append(Array(missing[..<midpoint]))
                    next.append(Array(missing[midpoint...]))
                } else {
                    next.append(missing)
                }
            }
            guard !next.isEmpty else { break }
            pending = next
            let remaining = next.reduce(0) { $0 + $1.count }
            let message = "第 \(chunk.index + 1) 段补译第 \(round + 1)/2 轮，剩余 \(remaining) 句，分 \(next.count) 批。"
            onEvent(.log(jobID: jobID, message: message))
            onEvent(.streamReset(jobID: jobID, role: role, chunkIndex: chunk.index, message: message))
        }
        let missing = plan.sentences.map(\.id).filter { accepted[$0] == nil }
        guard missing.isEmpty else {
            throw BatchCoverageFailure(chunkIndex: chunk.index, missingIDs: missing, tokens: tokens, reason: lastFailure)
        }
        let result = plan.assemble(.init(sentences: Array(accepted.values)))
        var attempt = TranslationAttempt(translation: result.text, temperature: temperature)
        attempt.sentencePairs = result.pairs
        return ChunkTranslation(attempt: attempt, tokens: tokens)
    }

    private struct ChunkReview: Sendable {
        let review: TranslationReview
        let snapshot: AgentOutputSnapshot?
        let tokens: Int
    }

    private func reviewChunks(_ indices: [Int], job: inout TranslationJob, settings: AppSettings, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws {
        let guide = job.guide ?? TranslationGuide()
        let direct = job.workflow == .batch
        let automaticOnly = direct && !settings.batchModelReview
        let jobID = job.id
        let total = job.chunks.count
        try await withThrowingTaskGroup(of: (Int, ChunkReview).self) { group in
            var pending = indices.filter {
                guard job.chunks[$0].status != .flagged, let attempt = job.chunks[$0].latestAttempt else { return false }
                return attempt.review == nil
            }
            let round = Set(pending.map { job.chunks[$0].index })
            var active = 0
            var failure: Error?
            while true {
                if Task.isCancelled || failure != nil { group.cancelAll() }
                while !Task.isCancelled, failure == nil, active < settings.requestConcurrency, let offset = pending.firstIndex(where: {
                    direct || canReview(job.chunks[$0], in: job, round: round)
                }) {
                    let index = pending.remove(at: offset)
                    let chunk = job.chunks[index]
                    guard let attempt = chunk.latestAttempt else { continue }
                    let previous = direct ? "" : previousTranslation(for: chunk, in: job)
                    let chunkGuide = direct ? batchGuide(guide, for: chunk, settings: settings) : guide
                    job.chunks[index].status = .reviewing
                    group.addTask {
                        let result = try await reviewChunk(chunk, attempt: attempt, previous: previous, guide: chunkGuide,
                            total: total, settings: settings, jobID: jobID, automaticOnly: automaticOnly, onEvent: onEvent)
                        return (index, result)
                    }
                    active += 1
                }
                guard let outcome = await group.nextResult() else { break }
                active -= 1
                guard case .success(let (index, result)) = outcome else {
                    if case .failure(let error) = outcome, failure == nil { failure = error }
                    continue
                }
                job.totalTokens += result.tokens
                job.controllerTokens += result.tokens
                if let snapshot = result.snapshot { storeAgentSnapshot(snapshot, in: &job) }
                let previousOutput = job.chunks[index].finalTranslation
                if automaticOnly {
                    applyBatchQuality(result.review, to: &job.chunks[index], settings: settings)
                } else {
                    applyReview(result.review, to: &job.chunks[index], settings: settings)
                }
                job.updatedAt = .now
                if direct {
                    try await store.saveBatchProgress(job, at: index, outputChanged: previousOutput != job.chunks[index].finalTranslation)
                } else {
                    try await store.save(job)
                }
                if !automaticOnly { onEvent(.snapshot(jobID: jobID, role: "审校", chunkOutput: result.snapshot)) }
                onEvent(.chunk(jobID: jobID, chunkIndex: job.chunks[index].index))
            }
            try Task.checkCancellation()
            if let failure { throw failure }
        }
    }

    private func qualityReport(_ chunk: TranslationChunk, attempt: TranslationAttempt, previous: String,
                               guide: TranslationGuide, settings: AppSettings) -> QualityReport {
        TranslationQuality.inspect(
            source: chunk.source,
            translation: attempt.translation,
            sourceLanguage: guide.sourceLanguage,
            targetLanguage: settings.targetLanguage,
            glossary: PromptBuilder.relevantGlossary(in: chunk.source, guide: guide),
            previousTranslation: previous,
            finishReason: attempt.finishReason,
            // Aligned assembly already places paragraph breaks and removes recognized sentence wraps.
            checksParagraphLayout: attempt.sentencePairs == nil
        )
    }

    private func reviewChunk(_ chunk: TranslationChunk, attempt: TranslationAttempt, previous: String, guide: TranslationGuide,
                             total: Int, settings: AppSettings, jobID: UUID,
                             automaticOnly: Bool,
                             onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> ChunkReview {
        try Task.checkCancellation()
        let report = qualityReport(chunk, attempt: attempt, previous: previous, guide: guide, settings: settings)
        if automaticOnly {
            return ChunkReview(review: TranslationQuality.fallbackReview(for: report), snapshot: nil, tokens: 0)
        }
        let role = "审校"
        onEvent(.activity(jobID: jobID, role: role, action: "评审第 \(chunk.index + 1)/\(total) 个片段", chunkIndex: chunk.index))
        defer { onEvent(.streamFinished(jobID: jobID, role: role, chunkIndex: chunk.index)) }
        if !report.hardFailures.isEmpty {
            return ChunkReview(review: TranslationQuality.fallbackReview(for: report), snapshot: nil, tokens: 0)
        }
        let prompt = PromptBuilder.reviewer(chunk: chunk, translation: attempt.translation, guide: guide,
                                            settings: settings, qualityFindings: report.findings, sentencePairs: attempt.sentencePairs)
        do {
            let parsed = try await requestJSON(
                ReviewerResponse.self,
                prompt: prompt,
                model: settings.effectiveControllerModel,
                temperature: settings.controllerTemperature,
                maxTokens: 5_000,
                contextLength: settings.controllerContext,
                reasoningEffort: settings.controllerReasoning,
                plannerReasoning: settings.controllerModelReasoning,
                schema: Schemas.reviewer,
                jobID: jobID,
                role: role,
                chunkIndex: chunk.index,
                onEvent: onEvent
            )
            let payload = parsed.value
            let review = TranslationReview(
                scores: payload.scores,
                issues: Array(payload.issues.prefix(8)),
                revisionInstructions: Array(payload.revisionInstructions.prefix(4)).map { String($0.prefix(60)) },
                verdict: payload.verdict,
                comment: payload.comment,
                automaticChecks: report.findings,
                score: max(0, min(100, payload.scores.weighted - report.penalty)),
                modelReviewed: true
            )
            let snapshot = AgentOutputSnapshot(role: "reviewer", chunkIndex: chunk.index, rawJSON: parsed.rawJSON,
                                               structuredJSON: parsed.structuredJSON)
            return ChunkReview(review: review, snapshot: snapshot, tokens: parsed.promptTokens + parsed.completionTokens)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            var review = TranslationQuality.fallbackReview(for: report)
            if attempt.sentencePairs != nil {
                review.verdict = "revise"
                if case LMStudioError.insufficientContext = error {
                    review.comment = "主控上下文不足，无法完成逐句审校。请增加主控模型上下文后重试，或用更小的片段上限新建任务。"
                } else {
                    review.comment = "未取得模型逐句审校结果，请人工复核或重试。"
                }
            }
            return ChunkReview(review: review, snapshot: nil, tokens: 0)
        }
    }

    private func applyBatchQuality(_ review: TranslationReview, to chunk: inout TranslationChunk, settings: AppSettings) {
        guard let index = chunk.attempts.indices.last else { return }
        var localReview = review
        localReview.comment = "已完成本地质检。"
        chunk.attempts[index].review = localReview
        let start = min(index, max(0, chunk.retryCycleStartIndex ?? 0))
        // The local score ranks drafts within this cycle. It isn't a model review score.
        let best = bestAttempt(for: chunk, startingAt: start) ?? chunk.attempts[index]
        chunk.finalTranslation = best.translation
        chunk.reviewScore = nil
        let needsRetry = review.automaticChecks.contains(where: \.hard)
        if needsRetry, index - start < settings.maxRetries {
            chunk.status = .scouted
        } else {
            chunk.needsHumanReview = best.review?.automaticChecks.isEmpty == false
            chunk.status = chunk.needsHumanReview ? .flagged : .done
        }
    }

    private func applyReview(_ review: TranslationReview, to chunk: inout TranslationChunk, settings: AppSettings) {
        guard let attemptIndex = chunk.attempts.indices.last else { return }
        chunk.attempts[attemptIndex].review = review
        let cycleStart = min(chunk.attempts.count, max(0, chunk.retryCycleStartIndex ?? 0))
        if chunk.attempts[attemptIndex].sentencePairs != nil && !review.modelReviewed
            && !review.automaticChecks.contains(where: \.hard) {
            let bestReviewed = chunk.attempts.dropFirst(cycleStart)
                .filter { $0.review?.modelReviewed == true }
                .max { ($0.review?.score ?? -1) < ($1.review?.score ?? -1) }
            chunk.finalTranslation = bestReviewed?.translation ?? chunk.attempts[attemptIndex].translation
            chunk.reviewScore = bestReviewed?.review?.score
            chunk.status = .flagged
            chunk.needsHumanReview = true
            return
        }
        let passed = !review.automaticChecks.contains(where: \.hard) && review.verdict == "pass" && review.score >= settings.passScore
        if passed {
            chunk.finalTranslation = chunk.attempts[attemptIndex].translation
            chunk.reviewScore = review.score
            chunk.status = .done
            chunk.needsHumanReview = false
        } else {
            if let best = bestAttempt(for: chunk, startingAt: cycleStart) {
                chunk.finalTranslation = best.translation
                chunk.reviewScore = best.review?.score
            }
            if attemptIndex - cycleStart < settings.maxRetries {
                chunk.status = .scouted
            } else {
                chunk.status = .flagged
                chunk.needsHumanReview = true
            }
        }
    }

    private func boundedMemory(_ memory: String, oldMemory: String, settings: AppSettings, jobID: UUID, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws -> (text: String, promptTokens: Int, completionTokens: Int) {
        guard memory.count > settings.memoryMaxCharacters else { return (memory, 0, 0) }
        onEvent(.activity(jobID: jobID, role: "主控", action: "压缩剧情记忆"))
        let prompt = PromptBuilder.memoryCompression(memory, limit: settings.memoryMaxCharacters, settings: settings)
        let response: ChatResult
        do {
            response = try await requestText(
                model: settings.effectiveControllerModel,
                prompt: prompt,
                temperature: settings.controllerTemperature,
                maxTokens: settings.provider == .vllm ? nil : settings.memoryMaxCharacters * 2,
                contextLength: settings.controllerContext,
                reasoningEffort: settings.controllerReasoning,
                modelReasoning: settings.controllerModelReasoning,
                jobID: jobID, role: "主控", onEvent: onEvent
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            return (truncateMemory(memory, limit: settings.memoryMaxCharacters), 0, 0)
        }
        let compressed = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if compressed.count <= settings.memoryMaxCharacters {
            return (compressed, response.promptTokens, response.completionTokens)
        }
        let clipped = truncateMemory(compressed, limit: settings.memoryMaxCharacters)
        onEvent(.log(jobID: jobID, message: "记忆压缩后仍超限，已按行截断"))
        return (clipped.isEmpty ? oldMemory : clipped, response.promptTokens, response.completionTokens)
    }

    private func translateInParts(
        _ chunk: TranslationChunk,
        guide: TranslationGuide,
        previousTranslation: String,
        settings: AppSettings,
        jobID: UUID,
        revisionInstructions: [String],
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> (text: String, finishReason: String?, promptTokens: Int, completionTokens: Int) {
        let parts = TextChunker.makeChunks(fileIndex: chunk.fileIndex, fileName: chunk.fileName, text: chunk.source, maxCharacters: 2_500, contextCharacters: settings.contextCharacters)
        var promptTokens = 0
        var completionTokens = 0
        var finishReason: String?
        var translatedParts: [String] = []
        for (index, originalPart) in parts.enumerated() {
            try Task.checkCancellation()
            var part = originalPart
            part.summary = chunk.summary
            part.memoryBefore = chunk.memoryBefore
            part.translationNotes = chunk.translationNotes
            part.previousTail = index == 0 ? chunk.previousTail : String(parts[index - 1].source.suffix(settings.contextCharacters))
            part.nextHead = index + 1 == parts.count ? chunk.nextHead : String(parts[index + 1].source.prefix(settings.contextCharacters))
            let prompt = PromptBuilder.translator(chunk: part, previousTranslation: previousTranslation, guide: guide, settings: settings, revisionInstructions: revisionInstructions)
            let response = try await requestText(
                model: settings.effectiveTranslatorModel,
                prompt: prompt,
                temperature: 0.3,
                maxTokens: settings.provider == .vllm ? nil : TranslationOutputBudget.maxTokens(source: part.source, provider: settings.provider),
                contextLength: settings.effectiveTranslatorContext,
                reasoningEffort: "none",
                modelReasoning: settings.translatorModelReasoning,
                jobID: jobID, role: "翻译模型", chunkIndex: chunk.index, onEvent: onEvent
            )
            translatedParts.append(response.content)
            promptTokens += response.promptTokens
            completionTokens += response.completionTokens
            if response.finishReason == "length" {
                finishReason = "length"
            } else if finishReason != "length" {
                finishReason = response.finishReason
            }
        }
        return (Self.reassembleFallbackTranslations(parts: parts, translations: translatedParts), finishReason, promptTokens, completionTokens)
    }

    static func reassembleFallbackTranslations(parts: [TranslationChunk], translations: [String]) -> String {
        zip(parts, translations).map { part, translation in
            part.leadingWhitespace + translation.trimmingCharacters(in: .whitespacesAndNewlines) + part.trailingWhitespace
        }.joined()
    }

    private func persist(_ job: TranslationJob, event: String, onEvent: @escaping @Sendable (PipelineEvent) -> Void) async throws {
        var job = job
        job.updatedAt = .now
        try await store.save(job)
        try await store.appendLog(jobID: job.id, message: event)
        onEvent(.status(jobID: job.id, message: event))
        onEvent(.log(jobID: job.id, message: event))
    }

    private func streamHandler(jobID: UUID, role: String, chunkIndex: Int? = nil, onEvent: @escaping @Sendable (PipelineEvent) -> Void) -> @Sendable (String, String) -> Void {
        { kind, text in onEvent(.stream(jobID: jobID, role: role, kind: kind, text: text, chunkIndex: chunkIndex)) }
    }

    private func mergeGuide(existing: TranslationGuide?, update: TranslationGuide, source: String, sectionIDs: Set<String>) -> TranslationGuide {
        var result = existing ?? update
        if existing == nil { result.sections = [] }
        result.titleZh = firstNonempty(result.titleZh, update.titleZh)
        result.sourceLanguage = firstNonempty(result.sourceLanguage, update.sourceLanguage)
        result.genre = update.genre.isEmpty ? result.genre : update.genre
        result.synopsis = mergeDistinctText(result.synopsis, update.synopsis)
        result.style = TranslationStyle(
            narration: mergeDistinctText(result.style.narration, update.style.narration),
            tone: mergeDistinctText(result.style.tone, update.style.tone),
            diction: mergeDistinctText(result.style.diction, update.style.diction),
            dialogue: mergeDistinctText(result.style.dialogue, update.style.dialogue),
            punctuation: mergeDistinctText(result.style.punctuation, update.style.punctuation)
        )
        for rule in update.rules where !rule.isEmpty && !result.rules.contains(rule) { result.rules.append(rule) }
        for character in update.characters where !character.source.isEmpty && containsSource(character.source, in: source) {
            guard let index = result.characters.firstIndex(where: { $0.source.caseInsensitiveCompare(character.source) == .orderedSame }) else {
                var newCharacter = character
                newCharacter.aliases = character.aliases.filter { containsSource($0.source, in: source) }
                result.characters.append(newCharacter)
                continue
            }
            var stored = result.characters[index]
            if stored.target.isEmpty { stored.target = character.target }
            if stored.gender == "未知" && character.gender != "未知" { stored.gender = character.gender }
            stored.role = mergeDistinctText(stored.role, character.role)
            stored.voice = mergeDistinctText(stored.voice, character.voice)
            for alias in character.aliases where containsSource(alias.source, in: source) {
                if let aliasIndex = stored.aliases.firstIndex(where: { $0.source.caseInsensitiveCompare(alias.source) == .orderedSame }) {
                    if stored.aliases[aliasIndex].target.isEmpty { stored.aliases[aliasIndex].target = alias.target }
                } else {
                    stored.aliases.append(alias)
                }
            }
            result.characters[index] = stored
        }
        for term in update.terms where !term.source.isEmpty && containsSource(term.source, in: source) {
            guard let index = result.terms.firstIndex(where: { $0.source.caseInsensitiveCompare(term.source) == .orderedSame }) else {
                result.terms.append(term)
                continue
            }
            if result.terms[index].target.isEmpty { result.terms[index].target = term.target }
            if result.terms[index].category == "其他" && term.category != "其他" { result.terms[index].category = term.category }
            result.terms[index].note = mergeDistinctText(result.terms[index].note, term.note)
        }
        for section in update.sections where sectionIDs.contains(section.sectionID) && !section.evidence.isEmpty && source.contains(section.evidence) {
            guard let index = result.sections.firstIndex(where: { $0.sectionID == section.sectionID }) else {
                result.sections.append(section)
                continue
            }
            result.sections[index].sourceTitle = firstNonempty(result.sections[index].sourceTitle, section.sourceTitle)
            result.sections[index].sectionType = mergeDistinctText(result.sections[index].sectionType, section.sectionType)
            result.sections[index].summary = mergeDistinctText(result.sections[index].summary, section.summary)
            result.sections[index].evidence = mergeDistinctText(result.sections[index].evidence, section.evidence)
        }
        return result
    }

    private func firstNonempty(_ existing: String, _ update: String) -> String {
        existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? update : existing
    }

    private func mergeDistinctText(_ existing: String, _ update: String) -> String {
        let oldValue = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        let newValue = update.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newValue.isEmpty else { return existing }
        guard !oldValue.isEmpty else { return update }
        if oldValue == newValue || oldValue.contains(newValue) { return existing }
        if newValue.contains(oldValue) { return update }
        return existing + "\n" + update
    }

    private func mergeNewTerms(_ terms: [GlossaryEntry], source: String, into job: inout TranslationJob) {
        guard var guide = job.guide else { return }
        for term in terms where !term.source.isEmpty && containsSource(term.source, in: source) {
            if !guide.terms.contains(where: { $0.source.caseInsensitiveCompare(term.source) == .orderedSame })
                && !guide.characters.contains(where: { $0.source.caseInsensitiveCompare(term.source) == .orderedSame }) {
                guide.terms.append(term)
            }
        }
        job.guide = guide
    }

    private func containsSource(_ term: String, in source: String) -> Bool {
        TranslationTextMetrics.containsSource(term, in: source)
    }

    private func previousChunk(for chunk: TranslationChunk, in job: TranslationJob) -> TranslationChunk? {
        job.chunks.filter { $0.fileIndex == chunk.fileIndex && $0.index < chunk.index }.max { $0.index < $1.index }
    }

    private func previousTranslation(for chunk: TranslationChunk, in job: TranslationJob) -> String {
        guard let previous = previousChunk(for: chunk, in: job) else { return "" }
        return previous.finalTranslation.isEmpty ? (previous.latestAttempt?.translation ?? "") : previous.finalTranslation
    }

    private func canReview(_ chunk: TranslationChunk, in job: TranslationJob, round: Set<Int>) -> Bool {
        guard let previous = previousChunk(for: chunk, in: job), round.contains(previous.index),
              let draft = previous.latestAttempt, draft.review == nil else { return true }
        // A first review has only one candidate. A retry can replace the preceding text used to check overlap.
        return previous.attempts.count == 1 && (previous.finalTranslation.isEmpty || previous.finalTranslation == draft.translation)
    }

    private func bestAttempt(for chunk: TranslationChunk, startingAt index: Int) -> TranslationAttempt? {
        chunk.attempts.dropFirst(index).max { ($0.review?.score ?? -1) < ($1.review?.score ?? -1) }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ response: String) throws -> T {
        var value = response.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("```"), let firstNewline = value.firstIndex(of: "\n"), let fence = value.range(of: "```", options: .backwards), fence.lowerBound > firstNewline {
            value = String(value[value.index(after: firstNewline)..<fence.lowerBound])
        }
        guard let data = value.data(using: .utf8) else { throw LMStudioError.invalidResponse }
        return try JSONDecoder().decode(type, from: data)
    }

    private static func plannerValidationError(_ guide: TranslationGuide) -> String? {
        let requiredFields: [(String, String)] = [
            ("title_zh", guide.titleZh),
            ("style.tone", guide.style.tone),
            ("style.dialogue", guide.style.dialogue)
        ]
        let missing = requiredFields.filter { $0.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.map(\.0)
        if !missing.isEmpty { return "以下必填字段必须有实质内容：\(missing.joined(separator: ", "))。" }
        let ruleCount = guide.rules.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        guard (1...5).contains(ruleCount) else { return "rules 必须包含 1 至 5 条非空翻译守则。" }
        return nil
    }

    private func requestText(
        model: String, prompt: ChatPrompt, temperature: Double, maxTokens: Int?, contextLength: Int,
        reasoningEffort: String, modelReasoning: PlannerReasoning = .standard,
        jobID: UUID, role: String, chunkIndex: Int? = nil, onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> ChatResult {
        var effort = modelReasoning
        var retryTokens = (prompt: 0, completion: 0)
        for attempt in 0..<3 {
            do {
                var result = try await client.chat(
                    model: model, prompt: prompt, temperature: temperature, maxTokens: maxTokens,
                    contextLength: contextLength, reasoningEffort: reasoningEffort, plannerReasoning: effort,
                    streamPreview: true,
                    onDelta: streamHandler(jobID: jobID, role: role, chunkIndex: chunkIndex, onEvent: onEvent)
                )
                result.promptTokens += retryTokens.prompt
                result.completionTokens += retryTokens.completion
                return result
            } catch {
                try Task.checkCancellation()
                guard attempt < 2, client.provider == .vllm, isRecoverableGenerationError(error) else { throw error }
                if case LMStudioError.emptyCompletion(_, _, let finish, _, _, _, let prompt, let completion, _) = error {
                    retryTokens.prompt += prompt
                    retryTokens.completion += completion
                    if finish == "length" { effort = .off }
                }
                try await prepareGenerationRetry(attempt, error: error, jobID: jobID, role: role, chunkIndex: chunkIndex, onEvent: onEvent)
            }
        }
        throw LMStudioError.invalidResponse
    }

    private func isRecoverableGenerationError(_ error: Error) -> Bool {
        switch error {
        case LMStudioError.emptyCompletion, LMStudioError.invalidResponse:
            return true
        case LMStudioError.http(let status, _):
            return status == 408 || status == 429 || (500...599).contains(status)
        case let error as URLError:
            return [.timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet].contains(error.code)
        default:
            return false
        }
    }

    private func prepareGenerationRetry(
        _ attempt: Int, error: Error, jobID: UUID, role: String, chunkIndex: Int?,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws {
        let message = "\(role)请求失败，自动重试 \(attempt + 1)/2：\(WorkspaceDiaryStore.redact(error.localizedDescription))"
        onEvent(.log(jobID: jobID, message: message))
        switch error {
        case is URLError, LMStudioError.http:
            try await Task.sleep(for: .seconds(attempt + 1))
        default:
            break
        }
        onEvent(.streamReset(jobID: jobID, role: role, chunkIndex: chunkIndex, message: message))
    }

    private struct StructuredRequestFailure: LocalizedError {
        let role: String
        let error: Error
        let tokens: Int

        var errorDescription: String? {
            "\(role)自动重试 2 次后仍失败。\(error.localizedDescription)"
        }
    }

    private func requestJSON<T: Codable>(
        _ type: T.Type,
        prompt: ChatPrompt,
        model: String,
        temperature: Double,
        maxTokens: Int,
        contextLength: Int,
        reasoningEffort: String,
        plannerReasoning: PlannerReasoning = .standard,
        thinkingTokenBudget: Int = 0,
        schema: [String: Any],
        jobID: UUID,
        role: String,
        chunkIndex: Int? = nil,
        recoverEmptyCompletion: Bool = false,
        validate: ((T) -> String?)? = nil,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> (value: T, promptTokens: Int, completionTokens: Int, rawJSON: String, structuredJSON: String) {
        var retryPrompt = prompt
        var promptTokens = 0
        var completionTokens = 0
        var effort = plannerReasoning
        var hadValidationFailure = false
        var lastError: Error = LMStudioError.invalidResponse
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                let response = try await client.chat(
                    model: model,
                    prompt: retryPrompt,
                    temperature: temperature,
                    maxTokens: client.provider == .vllm ? nil : maxTokens,
                    contextLength: contextLength,
                    reasoningEffort: reasoningEffort,
                    plannerReasoning: effort,
                    thinkingTokenBudget: thinkingTokenBudget,
                    responseSchema: schema,
                    streamPreview: true,
                    onDelta: streamHandler(jobID: jobID, role: role, chunkIndex: chunkIndex, onEvent: onEvent)
                )
                promptTokens += response.promptTokens
                completionTokens += response.completionTokens
                do {
                    let value = try decode(type, response.content)
                    if let validationError = validate?(value) {
                        throw TranslationPipelineError.invalidStructuredOutput(validationError)
                    }
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                    let structuredJSON = String(decoding: try encoder.encode(value), as: UTF8.self)
                    return (value, promptTokens, completionTokens, response.content, structuredJSON)
                } catch {
                    let validationError = error as? TranslationPipelineError
                        ?? .invalidStructuredOutput("响应不是符合要求的 JSON。")
                    hadValidationFailure = true
                    lastError = StructuredRequestFailure(role: role, error: validationError, tokens: promptTokens + completionTokens)
                    if attempt < 2 {
                        retryPrompt.user = prompt.user + "\n上一次\(validationError.localizedDescription)\n请严格按 JSON Schema 重新输出完整 JSON，不要使用 Markdown 代码块。"
                        if client.provider == .vllm && response.finishReason == "length" { effort = .off }
                        try await prepareGenerationRetry(attempt, error: validationError, jobID: jobID, role: role, chunkIndex: chunkIndex, onEvent: onEvent)
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if client.provider == .vllm {
                    guard isRecoverableGenerationError(error) else { throw error }
                } else {
                    if case LMStudioError.http(let status, _) = error, status == 401 || status == 403 { throw error }
                    if case LMStudioError.emptyCompletion = error, !recoverEmptyCompletion { throw error }
                    if case LMStudioError.providerStreamError = error { throw error }
                }
                lastError = error
                if case LMStudioError.emptyCompletion(_, _, let finish, _, _, _, let usedPrompt, let usedCompletion, _) = error {
                    promptTokens += usedPrompt
                    completionTokens += usedCompletion
                    if finish == "length" { effort = .off }
                    if hadValidationFailure || recoverEmptyCompletion {
                        lastError = StructuredRequestFailure(role: role, error: error, tokens: promptTokens + completionTokens)
                    }
                }
                if attempt < 2 {
                    try await prepareGenerationRetry(attempt, error: error, jobID: jobID, role: role, chunkIndex: chunkIndex, onEvent: onEvent)
                }
            }
        }
        throw lastError
    }

    private func estimateTokens(_ text: String) -> Int {
        TranslationTextMetrics.estimatedTokens(text)
    }

    private func detectLanguage(_ text: String) -> String {
        var kana = 0
        var hangul = 0
        var latin = 0
        var letters = 0
        for scalar in text.unicodeScalars {
            let value = Int(scalar.value)
            if (0x3040...0x30FF).contains(value) { kana += 1 }
            else if (0xAC00...0xD7AF).contains(value) { hangul += 1 }
            else if (0x0041...0x005A).contains(value) || (0x0061...0x007A).contains(value) { latin += 1 }
            if CharacterSet.letters.contains(scalar) { letters += 1 }
        }
        let nonLatin = max(kana, hangul)
        if nonLatin > 0 && (latin == 0 || nonLatin * 10 >= latin) {
            return kana >= hangul ? "日语" : "韩语"
        }
        if letters > 0 && latin * 2 >= letters { return "英语" }
        if kana > 0 { return "日语" }
        if hangul > 0 { return "韩语" }
        return "未知语言"
    }

    private func truncateMemory(_ memory: String, limit: Int) -> String {
        var lines = memory.components(separatedBy: "\n")
        while lines.joined(separator: "\n").count > limit, lines.count > 1 { lines.remove(at: min(2, lines.count - 1)) }
        let remaining = lines.joined(separator: "\n")
        return String(remaining.prefix(limit))
    }

    private var emptyMemory: String {
        "# 剧情记忆\n## 主线进展\n- 暂无\n## 人物状态\n- 暂无\n## 伏笔与悬念\n- 暂无\n## 最新进展\n暂无"
    }
}

private enum Schemas {
    static func alignedTranslation(sentenceCount: Int, allowsPartial: Bool = false) -> [String: Any] {
        ["name": "aligned_translation", "strict": true,
         "schema": ["type": "object", "properties": [
            "sentences": ["type": "array", "minItems": allowsPartial ? 0 : sentenceCount, "maxItems": sentenceCount,
                          "items": ["type": "object", "properties": ["id": ["type": "integer"], "translation": string],
                                    "required": ["id", "translation"], "additionalProperties": false]]
         ], "required": ["sentences"], "additionalProperties": false]]
    }

    static let guide: [String: Any] = [
        "name": "translation_guide",
        "strict": true,
        "schema": [
            "type": "object",
            "properties": [
                "title_zh": string,
                "style": compactStyle,
                "characters": ["type": "array", "items": ["type": "object", "properties": [
                    "source": string, "target": string,
                    "gender": ["type": "string", "enum": ["男", "女", "未知"]],
                    "voice": string,
                    "aliases": aliasArray
                ], "required": ["source", "target", "gender", "voice", "aliases"], "additionalProperties": false]],
                "terms": ["type": "array", "items": ["type": "object", "properties": ["source": string, "target": string], "required": ["source", "target"], "additionalProperties": false]],
                "rules": ["type": "array", "items": string, "minItems": 1, "maxItems": 5]
            ],
            "required": ["title_zh", "style", "characters", "terms", "rules"],
            "additionalProperties": false
        ]
    ]

    static let guideMerge: [String: Any] = [
        "name": "translation_guide_merge",
        "strict": true,
        "schema": [
            "type": "object",
            "properties": [
                "title_zh": string,
                "style": compactStyle,
                "characters": ["type": "array", "items": ["type": "object", "properties": [
                    "source": string, "target": string, "aliases": aliasArray
                ], "required": ["source", "target", "aliases"], "additionalProperties": false]],
                "rules": ["type": "array", "items": string, "minItems": 1, "maxItems": 5]
            ],
            "required": ["title_zh", "style", "characters", "rules"],
            "additionalProperties": false
        ]
    ]

    static func scout(summaryLimit: Int, memoryLimit: Int) -> [String: Any] {
        ["name": "scout_result", "strict": true,
        "schema": ["type": "object", "properties": [
            "summary": ["type": "string", "maxLength": summaryLimit],
            "new_terms": termArray,
            "translation_notes": ["type": "array", "items": ["type": "string", "maxLength": 60], "maxItems": 3],
            "memory": ["type": "string", "maxLength": memoryLimit]
        ], "required": ["summary", "new_terms", "translation_notes", "memory"], "additionalProperties": false]]
    }

    static let reviewer: [String: Any] = [
        "name": "translation_review", "strict": true,
        "schema": ["type": "object", "properties": [
            "scores": ["type": "object", "properties": ["accuracy": integer, "completeness": integer, "terminology": integer, "fluency": integer, "style": integer], "required": ["accuracy", "completeness", "terminology", "fluency", "style"], "additionalProperties": false],
            "issues": ["type": "array", "maxItems": 8, "items": ["type": "object", "properties": ["type": ["type": "string", "enum": ["误译", "漏译", "增译", "术语", "风格", "语病", "越界"]], "severity": ["type": "string", "enum": ["严重", "一般", "轻微"]], "source": ["type": "string", "maxLength": 60], "translation": ["type": "string", "maxLength": 60], "suggestion": string], "required": ["type", "severity", "source", "translation", "suggestion"], "additionalProperties": false]],
            "revision_instructions": ["type": "array", "items": ["type": "string", "maxLength": 60], "minItems": 0, "maxItems": 4],
            "verdict": ["type": "string", "enum": ["pass", "revise"]],
            "comment": string
        ], "required": ["scores", "issues", "revision_instructions", "verdict", "comment"], "additionalProperties": false]
    ]

    private static let string: [String: Any] = ["type": "string"]
    private static let integer: [String: Any] = ["type": "integer", "minimum": 0, "maximum": 10]
    private static let compactStyle: [String: Any] = [
        "type": "object",
        "properties": ["tone": string, "dialogue": string],
        "required": ["tone", "dialogue"],
        "additionalProperties": false
    ]
    private static let aliasArray: [String: Any] = [
        "type": "array",
        "items": ["type": "object", "properties": ["source": string, "target": string], "required": ["source", "target"], "additionalProperties": false]
    ]
    private static let termArray: [String: Any] = ["type": "array", "items": ["type": "object", "properties": ["source": string, "target": string, "category": ["type": "string", "enum": ["人名", "地名", "组织", "物品", "术语", "称谓", "其他"]], "note": string], "required": ["source", "target", "category", "note"], "additionalProperties": false]]
}
