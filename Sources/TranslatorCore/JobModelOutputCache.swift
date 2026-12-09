import Foundation

enum StreamPreviewLimits {
    static let reasoning = 480
    static let content = 4_096
}

func appendPreview(_ text: String, to preview: inout String, limit: Int) {
    preview = String((preview + text.suffix(limit)).suffix(limit))
}

public struct JobModelOutput: Equatable, Sendable {
    public var activity: String
    public var controllerReasoning: String
    public var controllerOutput: String
    public var isControllerOutputInProgress: Bool
    public var translator: String

    public init(activity: String = "", controllerReasoning: String = "", controllerOutput: String = "", isControllerOutputInProgress: Bool = false, translator: String = "") {
        self.activity = activity
        self.controllerReasoning = controllerReasoning
        self.controllerOutput = controllerOutput
        self.isControllerOutputInProgress = isControllerOutputInProgress
        self.translator = translator
    }
}

public struct ChunkModelOutput: Equatable, Identifiable, Sendable {
    public let id: Int
    public var reasoning = ""
    public var content = ""
    public var isInProgress = true
    public var snapshot: AgentOutputSnapshot?
}

public struct JobModelOutputCache: Sendable {
    private var outputs: [UUID: JobModelOutput] = [:]
    private var chunkOutputsByJob: [UUID: [String: [ChunkModelOutput]]] = [:]
    private var latestRoles: [UUID: String] = [:]

    public init() {}

    public func output(for jobID: UUID?) -> JobModelOutput {
        jobID.flatMap { outputs[$0] } ?? JobModelOutput()
    }

    public func chunkOutputs(for jobID: UUID?, role: String) -> [ChunkModelOutput] {
        jobID.flatMap { chunkOutputsByJob[$0]?[role] } ?? []
    }

    public func activity(for jobID: UUID, fallback: String) -> String {
        let activity = outputs[jobID]?.activity ?? ""
        return activity.isEmpty ? fallback : activity
    }

    public func latestRole(for jobID: UUID?) -> String? {
        jobID.flatMap { latestRoles[$0] }
    }

    public mutating func setActivity(jobID: UUID, text: String) {
        var output = outputs[jobID] ?? JobModelOutput()
        output.activity = text
        outputs[jobID] = output
    }

    public mutating func begin(jobID: UUID, role: String, chunkIndex: Int? = nil) {
        latestRoles[jobID] = role
        if let chunkIndex {
            var recent = chunkOutputs(for: jobID, role: role)
            recent.removeAll { $0.id == chunkIndex }
            if recent.count >= AppSettings.concurrentRequestRange.upperBound,
               let oldestFinished = recent.firstIndex(where: { !$0.isInProgress }) {
                recent.remove(at: oldestFinished)
            }
            recent.append(ChunkModelOutput(id: chunkIndex))
            chunkOutputsByJob[jobID, default: [:]][role] = recent
            return
        }
        var output = outputs[jobID] ?? JobModelOutput()
        if isController(role) {
            output.controllerReasoning = ""
            output.controllerOutput = ""
            output.isControllerOutputInProgress = true
        } else {
            output.translator = ""
        }
        outputs[jobID] = output
    }

    public mutating func append(jobID: UUID, role: String, kind: String, text: String, chunkIndex: Int? = nil) {
        if let chunkIndex {
            guard let index = chunkOutputsByJob[jobID]?[role]?.firstIndex(where: { $0.id == chunkIndex }) else { return }
            guard var output = chunkOutputsByJob[jobID]?[role]?[index] else { return }
            if kind == "reasoning" {
                appendPreview(text, to: &output.reasoning, limit: StreamPreviewLimits.reasoning)
            } else {
                appendPreview(text, to: &output.content, limit: StreamPreviewLimits.content)
            }
            chunkOutputsByJob[jobID]?[role]?[index] = output
            return
        }
        var output = outputs[jobID] ?? JobModelOutput()
        if isController(role) {
            if kind == "reasoning" {
                appendPreview(text, to: &output.controllerReasoning, limit: StreamPreviewLimits.reasoning)
            } else {
                appendPreview(text, to: &output.controllerOutput, limit: StreamPreviewLimits.content)
            }
        } else {
            appendPreview(text, to: &output.translator, limit: StreamPreviewLimits.content)
        }
        outputs[jobID] = output
    }

    public mutating func completeController(jobID: UUID) {
        var output = outputs[jobID] ?? JobModelOutput()
        output.isControllerOutputInProgress = false
        outputs[jobID] = output
    }

    public mutating func finish(jobID: UUID, role: String, chunkIndex: Int) {
        guard let index = chunkOutputsByJob[jobID]?[role]?.firstIndex(where: { $0.id == chunkIndex }) else { return }
        chunkOutputsByJob[jobID]?[role]?[index].isInProgress = false
    }

    public mutating func setSnapshot(_ snapshot: AgentOutputSnapshot, jobID: UUID, role: String) {
        guard let index = chunkOutputsByJob[jobID]?[role]?.firstIndex(where: { $0.id == snapshot.chunkIndex }) else { return }
        chunkOutputsByJob[jobID]?[role]?[index].snapshot = snapshot
    }

    public mutating func remove(jobID: UUID) {
        outputs.removeValue(forKey: jobID)
        chunkOutputsByJob.removeValue(forKey: jobID)
        latestRoles.removeValue(forKey: jobID)
    }

    private func isController(_ role: String) -> Bool {
        ["主控", "预读", "审校"].contains(role)
    }
}
