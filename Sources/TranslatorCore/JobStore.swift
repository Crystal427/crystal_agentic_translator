import Foundation

public actor JobStore {
    public nonisolated let rootURL: URL
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(rootURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.rootURL = rootURL ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CrystalAgenticTranslator", isDirectory: true)
        encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    public func loadSettings() throws -> AppSettings {
        let url = rootURL.appendingPathComponent("settings.json")
        guard fileManager.fileExists(atPath: url.path) else { return AppSettings() }
        return try decoder.decode(AppSettings.self, from: Data(contentsOf: url))
    }

    public func saveSettings(_ settings: AppSettings) throws {
        try write(encoder.encode(settings), to: rootURL.appendingPathComponent("settings.json"))
    }

    public func loadSettingsProfiles() throws -> SettingsProfiles? {
        let url = rootURL.appendingPathComponent("settings-profiles.json")
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return try decoder.decode(SettingsProfiles.self, from: Data(contentsOf: url))
    }

    public func saveSettingsProfiles(_ profiles: SettingsProfiles) throws {
        try write(encoder.encode(profiles), to: rootURL.appendingPathComponent("settings-profiles.json"))
    }

    public func loadJobs() throws -> [TranslationJob] {
        let jobsURL = rootURL.appendingPathComponent("jobs", isDirectory: true)
        guard fileManager.fileExists(atPath: jobsURL.path) else { return [] }
        return try fileManager.contentsOfDirectory(at: jobsURL, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { $0.hasDirectoryPath }
            .compactMap { directory in
                let url = directory.appendingPathComponent("job.json")
                guard fileManager.fileExists(atPath: url.path) else { return nil }
                return try decoder.decode(TranslationJob.self, from: Data(contentsOf: url))
            }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    public func loadJob(id: UUID) throws -> TranslationJob? {
        let url = jobDirectory(id).appendingPathComponent("job.json")
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return try decoder.decode(TranslationJob.self, from: Data(contentsOf: url))
    }

    public func save(_ job: TranslationJob) throws {
        let directory = jobDirectory(job.id)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: directory.appendingPathComponent("source", isDirectory: true), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: directory.appendingPathComponent("chunks", isDirectory: true), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: directory.appendingPathComponent("memory", isDirectory: true), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: directory.appendingPathComponent("output", isDirectory: true), withIntermediateDirectories: true)

        try write(encoder.encode(job), to: directory.appendingPathComponent("job.json"))
        for (index, file) in job.sourceFiles.enumerated() {
            let safeName = String(file.name.filter { $0.isLetter || $0.isNumber || " .-_".contains($0) }.prefix(100))
            try write(Data(file.text.utf8), to: directory.appendingPathComponent("source").appendingPathComponent(String(format: "%02d-%@.txt", index + 1, safeName)))
        }
        for chunk in job.chunks {
            try writeChunk(chunk, in: directory)
        }
        if let guide = job.guide {
            try write(encoder.encode(guide), to: directory.appendingPathComponent("guide.json"))
            try write(Data(guideMarkdown(guide).utf8), to: directory.appendingPathComponent("guide.md"))
        }
        try write(Data(job.memory.utf8), to: directory.appendingPathComponent("memory.md"))
        for snapshot in job.memoryHistory {
            try write(Data(snapshot.text.utf8), to: directory.appendingPathComponent("memory").appendingPathComponent(String(format: "%05d.md", snapshot.afterChunk + 1)))
        }
        for index in job.sourceFiles.indices { try writeOutput(for: job, fileIndex: index, in: directory) }
    }

    /// The job snapshot is authoritative. Refresh only the derived files affected by this result.
    func saveBatchProgress(_ job: TranslationJob, at index: Int, outputChanged: Bool) throws {
        let directory = jobDirectory(job.id)
        let chunk = job.chunks[index]
        try write(encoder.encode(job), to: directory.appendingPathComponent("job.json"))
        try writeChunk(chunk, in: directory)
        if outputChanged { try writeOutput(for: job, fileIndex: chunk.fileIndex, in: directory) }
    }

    func loadBatchCheckpoint(jobID: UUID, chunkID: UUID) -> BatchTranslationCheckpoint? {
        guard let data = try? Data(contentsOf: batchCheckpointURL(jobID: jobID, chunkID: chunkID)) else { return nil }
        return try? decoder.decode(BatchTranslationCheckpoint.self, from: data)
    }

    func saveBatchCheckpoint(_ checkpoint: BatchTranslationCheckpoint, jobID: UUID, chunkID: UUID) throws {
        try write(encoder.encode(checkpoint), to: batchCheckpointURL(jobID: jobID, chunkID: chunkID))
    }

    func removeBatchCheckpoint(jobID: UUID, chunkID: UUID) {
        try? fileManager.removeItem(at: batchCheckpointURL(jobID: jobID, chunkID: chunkID))
    }

    private func batchCheckpointURL(jobID: UUID, chunkID: UUID) -> URL {
        jobDirectory(jobID).appendingPathComponent("batch").appendingPathComponent("\(chunkID).json")
    }

    private func writeChunk(_ chunk: TranslationChunk, in directory: URL) throws {
        let name = String(format: "%05d.json", chunk.index + 1)
        try write(encoder.encode(chunk), to: directory.appendingPathComponent("chunks").appendingPathComponent(name))
    }

    private func writeOutput(for job: TranslationJob, fileIndex: Int, in directory: URL) throws {
        let output = mergedOutput(for: job, fileIndex: fileIndex)
        let base = URL(fileURLWithPath: job.sourceFiles[fileIndex].name).deletingPathExtension().lastPathComponent
        let safeBase = String(base.filter { $0.isLetter || $0.isNumber || " .-_".contains($0) }.prefix(100))
        let name = String(format: "%02d-%@.zh.txt", fileIndex + 1, safeBase.isEmpty ? "source" : safeBase)
        try write(Data(output.utf8), to: directory.appendingPathComponent("output").appendingPathComponent(name))
    }

    public func deleteJob(id: UUID) throws {
        let directory = jobDirectory(id)
        if fileManager.fileExists(atPath: directory.path) { try fileManager.removeItem(at: directory) }
    }

    public func appendLog(jobID: UUID, message: String) throws {
        let directory = jobDirectory(jobID)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let record: [String: String] = ["timestamp": ISO8601DateFormatter().string(from: .now), "message": message]
        var data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
        data.append(0x0A)
        let url = directory.appendingPathComponent("events.log")
        if fileManager.fileExists(atPath: url.path) {
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            try handle.close()
        } else {
            try write(data, to: url)
        }
    }

    public func loadLog(jobID: UUID) throws -> [String] {
        let url = jobDirectory(jobID).appendingPathComponent("events.log")
        guard fileManager.fileExists(atPath: url.path) else { return [] }
        struct LogRecord: Decodable { var timestamp: String; var message: String }
        let data = try Data(contentsOf: url)
        var records: [String] = []
        var buffer = Data()
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: false) {
            if buffer.isEmpty && line.isEmpty { continue }
            if !buffer.isEmpty { buffer.append(0x0A) }
            buffer.append(contentsOf: line)
            if let record = try? decoder.decode(LogRecord.self, from: buffer) {
                records.append("\(record.timestamp) \(record.message)")
                buffer.removeAll(keepingCapacity: true)
            }
        }
        return records
    }

    public func output(for job: TranslationJob, fileIndex: Int) -> String {
        mergedOutput(for: job, fileIndex: fileIndex)
    }

    public func output(jobID: UUID, fileIndex: Int) throws -> String? {
        guard let job = try loadJob(id: jobID) else { return nil }
        return mergedOutput(for: job, fileIndex: fileIndex)
    }

    private func mergedOutput(for job: TranslationJob, fileIndex: Int) -> String {
        job.chunks.filter { $0.fileIndex == fileIndex }.sorted { $0.index < $1.index }.map { chunk in
            let body = chunk.finalTranslation.isEmpty ? "【待翻译：片段 \(chunk.index + 1)】" : chunk.finalTranslation
            return chunk.leadingWhitespace + body + chunk.trailingWhitespace
        }.joined()
    }

    private func jobDirectory(_ id: UUID) -> URL {
        rootURL.appendingPathComponent("jobs", isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func write(_ data: Data, to url: URL) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private func guideMarkdown(_ guide: TranslationGuide) -> String {
        var lines = ["# \(guide.titleZh)"]
        if !guide.genre.isEmpty { lines += ["", guide.genre] }
        if !guide.synopsis.isEmpty { lines += ["", "## 梗概", guide.synopsis] }
        lines += ["", "## 文风"]
        lines += [
            ("基调", guide.style.tone), ("叙述", guide.style.narration), ("用词", guide.style.diction),
            ("对话", guide.style.dialogue), ("标点", guide.style.punctuation)
        ].filter { !$0.1.isEmpty }.map { "- \($0.0)：\($0.1)" }
        lines += ["", "## 人物"]
        lines += guide.characters.map { character in
            let detail = [character.role, character.voice].filter { !$0.isEmpty }.joined(separator: "；")
            return detail.isEmpty ? "- \(character.source) → \(character.target)" : "- \(character.source) → \(character.target)：\(detail)"
        }
        lines += ["", "## 专名"] + guide.terms.map {
            let category = $0.category.trimmingCharacters(in: .whitespacesAndNewlines)
            return category.isEmpty || category == "其他" ? "- \($0.source) → \($0.target)" : "- \($0.source) → \($0.target)（\(category)）"
        }
        lines += ["", "## 翻译守则"] + guide.rules.enumerated().map { "\($0.offset + 1). \($0.element)" }
        return lines.joined(separator: "\n") + "\n"
    }
}
