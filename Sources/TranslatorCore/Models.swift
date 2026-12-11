import Foundation

public enum TranslationWorkflow: String, Codable, CaseIterable, Sendable {
    case batch
    case outline
}

public struct AppSettings: Codable, Equatable, Sendable {
    public static let plotMemoryCharacterRange = 1_024...16_384
    public static let concurrentRequestRange = 1...16

    public var provider: ModelProvider
    public var baseURL: String
    public var apiToken: String
    public var controllerModel: String
    public var translatorModel: String
    public var modelMode: ModelMode
    public var controllerContext: Int
    private var reasoningByModel: [String: ModelReasoningSettings] = [:]
    public var controllerReasoning: String {
        get { controllerReasoningSettings.legacyControllerEffort }
        set { controllerReasoningSettings.legacyControllerEffort = newValue }
    }
    public var controllerModelReasoning: PlannerReasoning {
        get { controllerReasoningSettings.effort }
        set { controllerReasoningSettings.effort = newValue }
    }
    public var translatorModelReasoning: PlannerReasoning {
        get { reasoningByModel[reasoningKey(effectiveTranslatorModel), default: .init()].effort }
        set { reasoningByModel[reasoningKey(effectiveTranslatorModel), default: .init()].effort = newValue }
    }
    public var plannerReadReasoning: PlannerReasoning {
        get { controllerReasoningSettings.plannerRead }
        set { controllerReasoningSettings.plannerRead = newValue }
    }
    public var plannerMergeReasoning: PlannerReasoning {
        get { controllerReasoningSettings.plannerMerge }
        set { controllerReasoningSettings.plannerMerge = newValue }
    }
    public var plannerReadThinkingTokens: Int {
        get { controllerReasoningSettings.readBudget }
        set { controllerReasoningSettings.readBudget = max(0, newValue) }
    }
    public var plannerMergeThinkingTokens: Int {
        get { controllerReasoningSettings.mergeBudget }
        set { controllerReasoningSettings.mergeBudget = max(0, newValue) }
    }
    public var controllerTemperature: Double
    public var translatorContext: Int
    public var translatorTemperature: Double
    public var modelStrategy: ModelStrategy
    public var maxChunkCharacters: Int
    public var contextCharacters: Int
    public var batchSize: Int
    public var concurrentRequests: Int
    public var passScore: Int
    public var maxRetries: Int
    public var sentenceAlignedTranslation: Bool
    public var translationWorkflow: TranslationWorkflow
    public var batchModelReview: Bool
    public var overviewMaxWindows: Int
    public var pauseAfterOverview: Bool
    public var memoryMaxCharacters: Int
    public var summaryMaxCharacters: Int
    public var sourceLanguage: String
    public var targetLanguage: String
    public var genre: String
    public var extraInstructions: String
    public var systemPrompts: [String: String]

    public init(
        provider: ModelProvider = .lmStudio,
        baseURL: String = "http://127.0.0.1:1234",
        apiToken: String = "",
        controllerModel: String = "hemmingway-1.5-i1",
        translatorModel: String = "index-translate-9b",
        modelMode: ModelMode = .dual,
        controllerContext: Int = 32_768,
        controllerReasoning: String = "low",
        controllerTemperature: Double = 0.3,
        translatorContext: Int = 32_768,
        translatorTemperature: Double = 0,
        modelStrategy: ModelStrategy = .swap,
        maxChunkCharacters: Int = 8_192,
        contextCharacters: Int = 512,
        batchSize: Int = 3,
        concurrentRequests: Int = 1,
        passScore: Int = 80,
        maxRetries: Int = 2,
        overviewMaxWindows: Int = 3,
        pauseAfterOverview: Bool = false,
        memoryMaxCharacters: Int = 2_048,
        summaryMaxCharacters: Int = 200,
        sourceLanguage: String = "auto",
        targetLanguage: String = "简体中文",
        genre: String = "小说",
        extraInstructions: String = "",
        systemPrompts: [String: String] = [:],
        plannerReadReasoning: PlannerReasoning = .standard,
        plannerMergeReasoning: PlannerReasoning = .standard,
        plannerReadThinkingTokens: Int = 0,
        plannerMergeThinkingTokens: Int = 0,
        sentenceAlignedTranslation: Bool = false,
        translationWorkflow: TranslationWorkflow = .batch,
        batchModelReview: Bool = false
    ) {
        self.provider = provider
        self.baseURL = baseURL
        self.apiToken = apiToken
        self.controllerModel = controllerModel
        self.translatorModel = translatorModel
        self.modelMode = modelMode
        self.controllerContext = controllerContext
        self.controllerTemperature = controllerTemperature
        self.translatorContext = translatorContext
        self.translatorTemperature = translatorTemperature
        self.modelStrategy = modelStrategy
        self.maxChunkCharacters = max(256, maxChunkCharacters)
        self.contextCharacters = max(0, contextCharacters)
        self.batchSize = min(4, max(2, batchSize))
        self.concurrentRequests = Self.clampConcurrency(concurrentRequests)
        self.passScore = min(100, max(0, passScore))
        self.maxRetries = max(0, maxRetries)
        self.sentenceAlignedTranslation = sentenceAlignedTranslation
        self.translationWorkflow = translationWorkflow
        self.batchModelReview = batchModelReview
        self.overviewMaxWindows = max(1, overviewMaxWindows)
        self.pauseAfterOverview = pauseAfterOverview
        self.memoryMaxCharacters = min(max(memoryMaxCharacters, Self.plotMemoryCharacterRange.lowerBound),
                                       Self.plotMemoryCharacterRange.upperBound)
        self.summaryMaxCharacters = max(40, summaryMaxCharacters)
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.genre = genre
        self.extraInstructions = extraInstructions
        self.systemPrompts = systemPrompts
        let reasoning = ModelReasoningSettings(
            legacyControllerEffort: controllerReasoning, plannerRead: plannerReadReasoning, plannerMerge: plannerMergeReasoning,
            readBudget: max(0, plannerReadThinkingTokens), mergeBudget: max(0, plannerMergeThinkingTokens)
        )
        if reasoning != ModelReasoningSettings() { controllerReasoningSettings = reasoning }
    }

    private func reasoningKey(_ model: String) -> String { "\(provider.rawValue):\(model)" }

    private var controllerReasoningSettings: ModelReasoningSettings {
        get { reasoningByModel[reasoningKey(effectiveControllerModel), default: .init()] }
        set { reasoningByModel[reasoningKey(effectiveControllerModel)] = newValue }
    }

    private enum CodingKeys: String, CodingKey {
        case provider, baseURL, apiToken, controllerModel, translatorModel, modelMode, controllerContext, controllerReasoning
        case controllerTemperature, translatorContext, translatorTemperature, modelStrategy, maxChunkCharacters
        case contextCharacters, batchSize, concurrentRequests, passScore, maxRetries, overviewMaxWindows, pauseAfterOverview
        case memoryMaxCharacters, summaryMaxCharacters, sourceLanguage, targetLanguage, genre, extraInstructions
        case systemPrompts
        case plannerReadReasoning, plannerMergeReasoning
        case plannerReadThinkingTokens, plannerMergeThinkingTokens
        case reasoningByModel
        case sentenceAlignedTranslation, translationWorkflow, batchModelReview
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppSettings()
        self.init(
            provider: try container.decodeIfPresent(ModelProvider.self, forKey: .provider) ?? defaults.provider,
            baseURL: try container.decodeIfPresent(String.self, forKey: .baseURL) ?? defaults.baseURL,
            apiToken: try container.decodeIfPresent(String.self, forKey: .apiToken) ?? "",
            controllerModel: try container.decodeIfPresent(String.self, forKey: .controllerModel) ?? defaults.controllerModel,
            translatorModel: try container.decodeIfPresent(String.self, forKey: .translatorModel) ?? defaults.translatorModel,
            modelMode: try container.decodeIfPresent(ModelMode.self, forKey: .modelMode) ?? defaults.modelMode,
            controllerContext: try container.decodeIfPresent(Int.self, forKey: .controllerContext) ?? defaults.controllerContext,
            controllerReasoning: try container.decodeIfPresent(String.self, forKey: .controllerReasoning) ?? defaults.controllerReasoning,
            controllerTemperature: try container.decodeIfPresent(Double.self, forKey: .controllerTemperature) ?? defaults.controllerTemperature,
            translatorContext: try container.decodeIfPresent(Int.self, forKey: .translatorContext) ?? defaults.translatorContext,
            translatorTemperature: try container.decodeIfPresent(Double.self, forKey: .translatorTemperature) ?? defaults.translatorTemperature,
            modelStrategy: try container.decodeIfPresent(ModelStrategy.self, forKey: .modelStrategy) ?? defaults.modelStrategy,
            maxChunkCharacters: try container.decodeIfPresent(Int.self, forKey: .maxChunkCharacters) ?? defaults.maxChunkCharacters,
            contextCharacters: try container.decodeIfPresent(Int.self, forKey: .contextCharacters) ?? defaults.contextCharacters,
            batchSize: try container.decodeIfPresent(Int.self, forKey: .batchSize) ?? defaults.batchSize,
            concurrentRequests: try container.decodeIfPresent(Int.self, forKey: .concurrentRequests) ?? defaults.concurrentRequests,
            passScore: try container.decodeIfPresent(Int.self, forKey: .passScore) ?? defaults.passScore,
            maxRetries: try container.decodeIfPresent(Int.self, forKey: .maxRetries) ?? defaults.maxRetries,
            overviewMaxWindows: try container.decodeIfPresent(Int.self, forKey: .overviewMaxWindows) ?? defaults.overviewMaxWindows,
            pauseAfterOverview: try container.decodeIfPresent(Bool.self, forKey: .pauseAfterOverview) ?? defaults.pauseAfterOverview,
            memoryMaxCharacters: try container.decodeIfPresent(Int.self, forKey: .memoryMaxCharacters) ?? defaults.memoryMaxCharacters,
            summaryMaxCharacters: try container.decodeIfPresent(Int.self, forKey: .summaryMaxCharacters) ?? defaults.summaryMaxCharacters,
            sourceLanguage: try container.decodeIfPresent(String.self, forKey: .sourceLanguage) ?? defaults.sourceLanguage,
            targetLanguage: try container.decodeIfPresent(String.self, forKey: .targetLanguage) ?? defaults.targetLanguage,
            genre: try container.decodeIfPresent(String.self, forKey: .genre) ?? defaults.genre,
            extraInstructions: try container.decodeIfPresent(String.self, forKey: .extraInstructions) ?? defaults.extraInstructions,
            systemPrompts: try container.decodeIfPresent([String: String].self, forKey: .systemPrompts) ?? [:],
            plannerReadReasoning: try container.decodeIfPresent(PlannerReasoning.self, forKey: .plannerReadReasoning) ?? .standard,
            plannerMergeReasoning: try container.decodeIfPresent(PlannerReasoning.self, forKey: .plannerMergeReasoning) ?? .standard,
            plannerReadThinkingTokens: try container.decodeIfPresent(Int.self, forKey: .plannerReadThinkingTokens) ?? 0,
            plannerMergeThinkingTokens: try container.decodeIfPresent(Int.self, forKey: .plannerMergeThinkingTokens) ?? 0,
            sentenceAlignedTranslation: try container.decodeIfPresent(Bool.self, forKey: .sentenceAlignedTranslation) ?? false,
            translationWorkflow: try container.decodeIfPresent(TranslationWorkflow.self, forKey: .translationWorkflow) ?? defaults.translationWorkflow,
            batchModelReview: try container.decodeIfPresent(Bool.self, forKey: .batchModelReview) ?? defaults.batchModelReview
        )
        if let stored = try container.decodeIfPresent([String: ModelReasoningSettings].self, forKey: .reasoningByModel) {
            reasoningByModel = stored
        } else if provider == .lmStudio, controllerReasoning != "low",
                  let legacyEffort = PlannerReasoning(rawValue: controllerReasoning) {
            controllerModelReasoning = legacyEffort.supported(by: provider)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(provider, forKey: .provider)
        try container.encode(baseURL, forKey: .baseURL)
        try container.encode(controllerModel, forKey: .controllerModel)
        try container.encode(translatorModel, forKey: .translatorModel)
        try container.encode(modelMode, forKey: .modelMode)
        try container.encode(controllerContext, forKey: .controllerContext)
        try container.encode(controllerTemperature, forKey: .controllerTemperature)
        try container.encode(translatorContext, forKey: .translatorContext)
        try container.encode(translatorTemperature, forKey: .translatorTemperature)
        try container.encode(modelStrategy, forKey: .modelStrategy)
        try container.encode(maxChunkCharacters, forKey: .maxChunkCharacters)
        try container.encode(contextCharacters, forKey: .contextCharacters)
        try container.encode(batchSize, forKey: .batchSize)
        try container.encode(concurrentRequests, forKey: .concurrentRequests)
        try container.encode(passScore, forKey: .passScore)
        try container.encode(maxRetries, forKey: .maxRetries)
        try container.encode(sentenceAlignedTranslation, forKey: .sentenceAlignedTranslation)
        try container.encode(translationWorkflow, forKey: .translationWorkflow)
        try container.encode(batchModelReview, forKey: .batchModelReview)
        try container.encode(overviewMaxWindows, forKey: .overviewMaxWindows)
        try container.encode(pauseAfterOverview, forKey: .pauseAfterOverview)
        try container.encode(memoryMaxCharacters, forKey: .memoryMaxCharacters)
        try container.encode(summaryMaxCharacters, forKey: .summaryMaxCharacters)
        try container.encode(sourceLanguage, forKey: .sourceLanguage)
        try container.encode(targetLanguage, forKey: .targetLanguage)
        try container.encode(genre, forKey: .genre)
        try container.encode(extraInstructions, forKey: .extraInstructions)
        if !systemPrompts.isEmpty { try container.encode(systemPrompts, forKey: .systemPrompts) }
        if !reasoningByModel.isEmpty { try container.encode(reasoningByModel, forKey: .reasoningByModel) }
    }

    private static func clampConcurrency(_ value: Int) -> Int {
        min(concurrentRequestRange.upperBound, max(concurrentRequestRange.lowerBound, value))
    }
}

public extension AppSettings {
    var requestConcurrency: Int {
        Self.clampConcurrency(concurrentRequests)
    }

    var effectiveControllerModel: String {
        provider == .glmCodingPlan ? "glm-5.3-flash" : controllerModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var effectiveTranslatorModel: String {
        modelMode == .single || provider == .glmCodingPlan ? effectiveControllerModel : translatorModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var effectivePlannerReadReasoning: PlannerReasoning { plannerEffort(plannerReadReasoning) }
    var effectivePlannerMergeReasoning: PlannerReasoning { plannerEffort(plannerMergeReasoning) }

    private func plannerEffort(_ preference: PlannerReasoning) -> PlannerReasoning {
        let override = preference.supported(by: provider)
        return override == .standard ? controllerModelReasoning.supported(by: provider) : override
    }

    var effectiveTranslatorContext: Int { modelMode == .single ? controllerContext : translatorContext }

    var hasValidContextLengths: Bool {
        hasValidContextLengths(requiringController: true)
    }

    func hasValidContextLengths(requiringController: Bool) -> Bool {
        if provider == .vllm { return controllerContext >= 1_024 }
        let range = 1_024...2_000_000
        return range.contains(effectiveTranslatorContext) && (!requiringController || range.contains(controllerContext))
    }
}

public enum ModelMode: String, Codable, CaseIterable, Sendable {
    case dual
    case single
}

public enum PlannerReasoning: String, Codable, Sendable {
    case standard, low, medium, high, on, off

    public static func options(for provider: ModelProvider) -> [Self] {
        switch provider {
        case .glmCodingPlan: [.standard, .on, .off]
        case .lmStudio: [.standard, .low, .medium, .high]
        case .vllm: [.standard, .low, .medium, .high, .off]
        }
    }

    public func supported(by provider: ModelProvider) -> Self {
        Self.options(for: provider).contains(self) ? self : .standard
    }
}

private struct ModelReasoningSettings: Codable, Equatable, Sendable {
    var legacyControllerEffort = "low"
    var effort: PlannerReasoning = .standard
    var plannerRead: PlannerReasoning = .standard
    var plannerMerge: PlannerReasoning = .standard
    var readBudget = 0
    var mergeBudget = 0
}

public enum ModelProvider: String, Codable, CaseIterable, Sendable {
    case lmStudio
    case glmCodingPlan
    case vllm

    public var displayName: String {
        switch self {
        case .lmStudio: "LM Studio"
        case .glmCodingPlan: "GLM Coding Plan"
        case .vllm: "vLLM"
        }
    }
}

public enum ModelStrategy: String, Codable, CaseIterable, Sendable {
    case swap
    case keep
}

public struct CharacterEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var source: String
    public var target: String
    public var gender: String
    public var role: String
    public var voice: String
    public var aliases: [GlossaryAlias]

    public init(id: UUID = UUID(), source: String, target: String, gender: String = "未知", role: String = "", voice: String = "", aliases: [GlossaryAlias] = []) {
        self.id = id
        self.source = source
        self.target = target
        self.gender = gender
        self.role = role
        self.voice = voice
        self.aliases = aliases
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        source = try container.decode(String.self, forKey: .source)
        target = try container.decode(String.self, forKey: .target)
        gender = try container.decodeIfPresent(String.self, forKey: .gender) ?? "未知"
        role = try container.decodeIfPresent(String.self, forKey: .role) ?? ""
        voice = try container.decodeIfPresent(String.self, forKey: .voice) ?? ""
        aliases = try container.decodeIfPresent([GlossaryAlias].self, forKey: .aliases) ?? []
    }

    enum CodingKeys: String, CodingKey { case id, source, target, gender, role, voice, aliases }
}

public struct GlossaryAlias: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var source: String
    public var target: String

    public init(id: UUID = UUID(), source: String, target: String) {
        self.id = id
        self.source = source
        self.target = target
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        source = try container.decode(String.self, forKey: .source)
        target = try container.decode(String.self, forKey: .target)
    }

    enum CodingKeys: String, CodingKey { case id, source, target }
}

public struct GlossaryEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var source: String
    public var target: String
    public var category: String
    public var note: String

    public init(id: UUID = UUID(), source: String, target: String, category: String = "其他", note: String = "") {
        self.id = id
        self.source = source
        self.target = target
        self.category = category
        self.note = note
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        source = try container.decode(String.self, forKey: .source)
        target = try container.decode(String.self, forKey: .target)
        category = try container.decodeIfPresent(String.self, forKey: .category) ?? "其他"
        note = try container.decodeIfPresent(String.self, forKey: .note) ?? ""
    }

    enum CodingKeys: String, CodingKey { case id, source, target, category, note }
}

public struct TranslationStyle: Codable, Equatable, Sendable {
    public var narration: String
    public var tone: String
    public var diction: String
    public var dialogue: String
    public var punctuation: String

    public init(narration: String = "", tone: String = "", diction: String = "", dialogue: String = "", punctuation: String = "") {
        self.narration = narration
        self.tone = tone
        self.diction = diction
        self.dialogue = dialogue
        self.punctuation = punctuation
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        narration = try container.decodeIfPresent(String.self, forKey: .narration) ?? ""
        tone = try container.decodeIfPresent(String.self, forKey: .tone) ?? ""
        diction = try container.decodeIfPresent(String.self, forKey: .diction) ?? ""
        dialogue = try container.decodeIfPresent(String.self, forKey: .dialogue) ?? ""
        punctuation = try container.decodeIfPresent(String.self, forKey: .punctuation) ?? ""
    }
}

public struct TranslationGuide: Codable, Equatable, Sendable {
    public var titleZh: String
    public var sourceLanguage: String
    public var genre: String
    public var synopsis: String
    public var style: TranslationStyle
    public var characters: [CharacterEntry]
    public var terms: [GlossaryEntry]
    public var rules: [String]
    public var sections: [SectionInsight]

    public init(titleZh: String = "", sourceLanguage: String = "", genre: String = "", synopsis: String = "", style: TranslationStyle = .init(), characters: [CharacterEntry] = [], terms: [GlossaryEntry] = [], rules: [String] = [], sections: [SectionInsight] = []) {
        self.titleZh = titleZh
        self.sourceLanguage = sourceLanguage
        self.genre = genre
        self.synopsis = synopsis
        self.style = style
        self.characters = characters
        self.terms = terms
        self.rules = rules
        self.sections = sections
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        titleZh = try container.decodeIfPresent(String.self, forKey: .titleZh) ?? ""
        sourceLanguage = try container.decodeIfPresent(String.self, forKey: .sourceLanguage) ?? ""
        genre = try container.decodeIfPresent(String.self, forKey: .genre) ?? ""
        synopsis = try container.decodeIfPresent(String.self, forKey: .synopsis) ?? ""
        style = try container.decodeIfPresent(TranslationStyle.self, forKey: .style) ?? .init()
        characters = try container.decodeIfPresent([CharacterEntry].self, forKey: .characters) ?? []
        terms = try container.decodeIfPresent([GlossaryEntry].self, forKey: .terms) ?? []
        rules = try container.decodeIfPresent([String].self, forKey: .rules) ?? []
        sections = try container.decodeIfPresent([SectionInsight].self, forKey: .sections) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case titleZh = "title_zh"
        case sourceLanguage = "source_language"
        case genre, synopsis, style, characters, terms, rules, sections
    }
}

public struct SectionInsight: Codable, Equatable, Identifiable, Sendable {
    public var sectionID: String
    public var sourceTitle: String
    public var sectionType: String
    public var summary: String
    public var evidence: String
    public var id: String { sectionID }

    public init(sectionID: String, sourceTitle: String, sectionType: String, summary: String, evidence: String) {
        self.sectionID = sectionID
        self.sourceTitle = sourceTitle
        self.sectionType = sectionType
        self.summary = summary
        self.evidence = evidence
    }

    enum CodingKeys: String, CodingKey {
        case sectionID = "section_id"
        case sourceTitle = "source_title"
        case sectionType = "section_type"
        case summary, evidence
    }
}

public struct DocumentSection: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var fileIndex: Int
    public var index: Int
    public var title: String
    public var marker: String
    public var startOffset: Int
    public var endOffset: Int
    public var isExplicit: Bool

    public init(id: String, fileIndex: Int, index: Int, title: String, marker: String, startOffset: Int, endOffset: Int, isExplicit: Bool = true) {
        self.id = id
        self.fileIndex = fileIndex
        self.index = index
        self.title = title
        self.marker = marker
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.isExplicit = isExplicit
    }
}

public struct PlannerWindowEvidence: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var fileIndex: Int
    public var fileName: String
    public var startOffset: Int
    public var endOffset: Int
    public var sectionIDs: [String]
    public var sourceDigest: String

    public init(id: String, fileIndex: Int, fileName: String, startOffset: Int, endOffset: Int, sectionIDs: [String], sourceDigest: String) {
        self.id = id
        self.fileIndex = fileIndex
        self.fileName = fileName
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.sectionIDs = sectionIDs
        self.sourceDigest = sourceDigest
    }
}

public struct PlannerCheckpoint: Codable, Equatable, Sendable {
    public var sourceDigest: String
    public var configurationDigest: String
    public var nextFileIndex: Int
    public var nextOffset: Int
    public var mergedGuide: TranslationGuide
    public var completedWindows: [PlannerWindowEvidence]
    // Non-nil for parallel planning, keyed by zero-based source window order.
    public var pendingDrafts: [Int: TranslationGuide]?

    public init(sourceDigest: String, configurationDigest: String, nextFileIndex: Int, nextOffset: Int, mergedGuide: TranslationGuide, completedWindows: [PlannerWindowEvidence], pendingDrafts: [Int: TranslationGuide]? = nil) {
        self.sourceDigest = sourceDigest
        self.configurationDigest = configurationDigest
        self.nextFileIndex = nextFileIndex
        self.nextOffset = nextOffset
        self.mergedGuide = mergedGuide
        self.completedWindows = completedWindows
        self.pendingDrafts = pendingDrafts
    }
}

public struct AgentOutputSnapshot: Codable, Equatable, Identifiable, Sendable {
    public var role: String
    public var chunkIndex: Int?
    public var windowIndex: Int?
    public var rawJSON: String
    public var structuredJSON: String
    public var updatedAt: Date
    public var id: String { role }

    public init(role: String, chunkIndex: Int? = nil, windowIndex: Int? = nil, rawJSON: String, structuredJSON: String, updatedAt: Date = .now) {
        self.role = role
        self.chunkIndex = chunkIndex
        self.windowIndex = windowIndex
        self.rawJSON = rawJSON
        self.structuredJSON = structuredJSON
        self.updatedAt = updatedAt
    }
}

public struct SourceDocument: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var text: String

    public init(id: UUID = UUID(), name: String, text: String) {
        self.id = id
        self.name = name
        self.text = text
    }
}

public enum ChunkStatus: String, Codable, CaseIterable, Sendable {
    case pending
    case scouted
    case translating
    case translated
    case reviewing
    case reviewed
    case done
    case flagged
}

public struct ReviewScores: Codable, Equatable, Sendable {
    public var accuracy: Int
    public var completeness: Int
    public var terminology: Int
    public var fluency: Int
    public var style: Int

    public init(accuracy: Int = 0, completeness: Int = 0, terminology: Int = 0, fluency: Int = 0, style: Int = 0) {
        self.accuracy = accuracy
        self.completeness = completeness
        self.terminology = terminology
        self.fluency = fluency
        self.style = style
    }

    public var weighted: Int {
        Int((Double(accuracy) * 0.35 + Double(completeness) * 0.25 + Double(terminology) * 0.15 + Double(fluency) * 0.15 + Double(style) * 0.10) * 10)
    }

    enum CodingKeys: String, CodingKey {
        case accuracy, completeness, terminology, fluency, style
    }
}

public struct ReviewIssue: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var type: String
    public var severity: String
    public var source: String
    public var translation: String
    public var suggestion: String

    public init(id: UUID = UUID(), type: String, severity: String, source: String = "", translation: String = "", suggestion: String = "") {
        self.id = id
        self.type = type
        self.severity = severity
        self.source = source
        self.translation = translation
        self.suggestion = suggestion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        type = try container.decode(String.self, forKey: .type)
        severity = try container.decode(String.self, forKey: .severity)
        source = try container.decodeIfPresent(String.self, forKey: .source) ?? ""
        translation = try container.decodeIfPresent(String.self, forKey: .translation) ?? ""
        suggestion = try container.decodeIfPresent(String.self, forKey: .suggestion) ?? ""
    }

    enum CodingKeys: String, CodingKey { case id, type, severity, source, translation, suggestion }
}

public struct TranslationReview: Codable, Equatable, Sendable {
    public var scores: ReviewScores
    public var issues: [ReviewIssue]
    public var revisionInstructions: [String]
    public var verdict: String
    public var comment: String
    public var automaticChecks: [QualityFinding]
    public var score: Int
    public var modelReviewed: Bool

    public init(scores: ReviewScores = .init(), issues: [ReviewIssue] = [], revisionInstructions: [String] = [], verdict: String = "revise", comment: String = "", automaticChecks: [QualityFinding] = [], score: Int = 0, modelReviewed: Bool = true) {
        self.scores = scores
        self.issues = issues
        self.revisionInstructions = revisionInstructions
        self.verdict = verdict
        self.comment = comment
        self.automaticChecks = automaticChecks
        self.score = score
        self.modelReviewed = modelReviewed
    }

    enum CodingKeys: String, CodingKey {
        case scores, issues, verdict, comment, score
        case revisionInstructions = "revision_instructions"
        case automaticChecks = "automatic_checks"
        case modelReviewed = "model_reviewed"
    }
}

public struct QualityFinding: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var message: String
    public var hard: Bool
    public var penalty: Int

    public init(id: UUID = UUID(), message: String, hard: Bool = false, penalty: Int = 0) {
        self.id = id
        self.message = message
        self.hard = hard
        self.penalty = penalty
    }
}

public enum TranslationAttemptOrigin: String, Codable, Equatable, Sendable {
    case model
    case manualEdit = "manual_edit"
}

public struct TranslationAttempt: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var translation: String
    var sentencePairs: [SentenceTranslationPair]?
    public var review: TranslationReview?
    public var origin: TranslationAttemptOrigin?
    public var automaticChecks: [QualityFinding]?
    public var temperature: Double
    public var finishReason: String?
    public var createdAt: Date
    public var isManualEdit: Bool {
        guard let origin else {
            return review?.modelReviewed == false && review?.comment == "手动编辑"
        }
        return origin == .manualEdit
    }

    public init(id: UUID = UUID(), translation: String, review: TranslationReview? = nil, origin: TranslationAttemptOrigin? = .model, automaticChecks: [QualityFinding]? = nil, temperature: Double = 0, finishReason: String? = nil, createdAt: Date = .now) {
        self.id = id
        self.translation = translation
        self.review = review
        self.origin = origin
        self.automaticChecks = automaticChecks
        self.temperature = temperature
        self.finishReason = finishReason
        self.createdAt = createdAt
    }
}

public struct TranslationChunk: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var index: Int
    public var fileIndex: Int
    public var fileName: String
    public var sectionID: String?
    public var sectionTitle: String?
    public var source: String
    public var leadingWhitespace: String
    public var trailingWhitespace: String
    public var previousTail: String
    public var nextHead: String
    public var summary: String
    public var translationNotes: [String]
    public var memoryBefore: String
    public var status: ChunkStatus
    public var attempts: [TranslationAttempt]
    public var explicitRetryPending: Bool?
    public var retryCycleStartIndex: Int?
    public var finalTranslation: String
    public var translationFailure: String?
    public var reviewScore: Int?
    public var needsHumanReview: Bool

    public init(id: UUID = UUID(), index: Int, fileIndex: Int, fileName: String, sectionID: String? = nil, sectionTitle: String? = nil, source: String, leadingWhitespace: String = "", trailingWhitespace: String = "", previousTail: String = "", nextHead: String = "", summary: String = "", translationNotes: [String] = [], memoryBefore: String = "", status: ChunkStatus = .pending, attempts: [TranslationAttempt] = [], explicitRetryPending: Bool? = nil, retryCycleStartIndex: Int? = nil, finalTranslation: String = "", reviewScore: Int? = nil, needsHumanReview: Bool = false) {
        self.id = id
        self.index = index
        self.fileIndex = fileIndex
        self.fileName = fileName
        self.sectionID = sectionID
        self.sectionTitle = sectionTitle
        self.source = source
        self.leadingWhitespace = leadingWhitespace
        self.trailingWhitespace = trailingWhitespace
        self.previousTail = previousTail
        self.nextHead = nextHead
        self.summary = summary
        self.translationNotes = translationNotes
        self.memoryBefore = memoryBefore
        self.status = status
        self.attempts = attempts
        self.explicitRetryPending = explicitRetryPending
        self.retryCycleStartIndex = retryCycleStartIndex
        self.finalTranslation = finalTranslation
        self.reviewScore = reviewScore
        self.needsHumanReview = needsHumanReview
    }

    public var rawText: String { leadingWhitespace + source + trailingWhitespace }
    public var latestAttempt: TranslationAttempt? { attempts.last }
    public var currentTranslation: String { finalTranslation.isEmpty ? (latestAttempt?.translation ?? "") : finalTranslation }

    public func translation(forAttempt index: Int?) -> String {
        guard let index, attempts.indices.contains(index) else { return currentTranslation }
        return attempts[index].translation
    }
}

public enum JobStatus: String, Codable, CaseIterable, Sendable {
    case queued
    case planning
    case awaitingGuide
    case running
    case paused
    case completed
    case failed
}

public struct MemorySnapshot: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var afterChunk: Int
    public var text: String

    public init(id: UUID = UUID(), afterChunk: Int, text: String) {
        self.id = id
        self.afterChunk = afterChunk
        self.text = text
    }
}

public struct TranslationJob: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var series: Bool
    public var workflow: TranslationWorkflow { storedWorkflow ?? .outline }
    private var storedWorkflow: TranslationWorkflow?
    public var status: JobStatus
    public var createdAt: Date
    public var updatedAt: Date
    public var startedAt: Date?
    public var sourceFiles: [SourceDocument]
    public var chunks: [TranslationChunk]
    public var sections: [DocumentSection]?
    public var guide: TranslationGuide?
    public var plannerCheckpoint: PlannerCheckpoint?
    public var agentOutputSnapshots: [AgentOutputSnapshot]?
    public var memory: String
    public var memoryHistory: [MemorySnapshot]
    public var totalTokens: Int
    public var controllerTokens: Int
    public var translatorTokens: Int
    public var error: String?

    public init(id: UUID = UUID(), name: String, series: Bool, status: JobStatus = .queued, createdAt: Date = .now, updatedAt: Date = .now, startedAt: Date? = nil, sourceFiles: [SourceDocument], chunks: [TranslationChunk], sections: [DocumentSection]? = nil, guide: TranslationGuide? = nil, plannerCheckpoint: PlannerCheckpoint? = nil, agentOutputSnapshots: [AgentOutputSnapshot]? = nil, memory: String = "", memoryHistory: [MemorySnapshot] = [], totalTokens: Int = 0, controllerTokens: Int = 0, translatorTokens: Int = 0, error: String? = nil, workflow: TranslationWorkflow = .outline) {
        self.id = id
        self.name = name
        self.series = series
        self.storedWorkflow = workflow == .outline ? nil : workflow
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.startedAt = startedAt
        self.sourceFiles = sourceFiles
        self.chunks = chunks
        self.sections = sections
        self.guide = guide
        self.plannerCheckpoint = plannerCheckpoint
        self.agentOutputSnapshots = agentOutputSnapshots
        self.memory = memory
        self.memoryHistory = memoryHistory
        self.totalTokens = totalTokens
        self.controllerTokens = controllerTokens
        self.translatorTokens = translatorTokens
        self.error = error
    }

    public var completedCount: Int {
        chunks.filter { $0.status == .done || ($0.status == .flagged && !$0.finalTranslation.isEmpty) }.count
    }
    public var averageScore: Int? {
        let values = chunks.compactMap(\.reviewScore)
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / values.count
    }
    public var flaggedCount: Int { chunks.filter(\.needsHumanReview).count }

    enum CodingKeys: String, CodingKey {
        case id, name, series, status, createdAt, updatedAt, startedAt, sourceFiles, chunks, sections, guide, plannerCheckpoint, agentOutputSnapshots, memory, memoryHistory, totalTokens, controllerTokens, translatorTokens, error
        case storedWorkflow = "workflow"
    }
}

public enum PipelineEvent: Sendable {
    case status(jobID: UUID, message: String)
    case activity(jobID: UUID, role: String, action: String, chunkIndex: Int? = nil)
    case stream(jobID: UUID, role: String, kind: String, text: String, chunkIndex: Int? = nil)
    case streamReset(jobID: UUID, role: String, chunkIndex: Int?, message: String)
    case streamFinished(jobID: UUID, role: String, chunkIndex: Int)
    case snapshot(jobID: UUID, role: String, chunkOutput: AgentOutputSnapshot? = nil)
    case chunk(jobID: UUID, chunkIndex: Int)
    case log(jobID: UUID, message: String)
}
