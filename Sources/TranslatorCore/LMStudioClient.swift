import Foundation

public struct HTTPPayload: Sendable {
    public var data: Data
    public var statusCode: Int

    public init(data: Data, statusCode: Int) {
        self.data = data
        self.statusCode = statusCode
    }
}

public protocol LMStudioTransport: Sendable {
    func send(_ request: URLRequest) async throws -> HTTPPayload
    func stream(_ request: URLRequest) -> AsyncThrowingStream<String, Error>
}

public struct URLSessionTransport: LMStudioTransport {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = AppSettings.concurrentRequestRange.upperBound
        return URLSession(configuration: configuration)
    }()

    public init() {}

    public func send(_ request: URLRequest) async throws -> HTTPPayload {
        do {
            let (data, response) = try await Self.session.data(for: request)
            try Task.checkCancellation()
            return HTTPPayload(data: data, statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        }
    }

    public func stream(_ request: URLRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await Self.session.bytes(for: request)
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard (200..<300).contains(code) else {
                        if code == 400 {
                            var body = Data()
                            for try await byte in bytes.prefix(8_192) { body.append(byte) }
                            if Self.isContextLengthError(body) { throw LMStudioError.providerContextExceeded }
                        }
                        throw LMStudioError.http(status: code, message: "Model provider returned HTTP \(code).")
                    }
                    var lineBytes: [UInt8] = []
                    var dataLines: [String] = []
                    var previousByteWasCarriageReturn = false
                    func processLine() {
                        let line = String(decoding: lineBytes, as: UTF8.self)
                        lineBytes.removeAll(keepingCapacity: true)
                        if line.isEmpty {
                            if !dataLines.isEmpty {
                                continuation.yield(dataLines.joined(separator: "\n"))
                                dataLines.removeAll(keepingCapacity: true)
                            }
                        } else if line.hasPrefix("data:") {
                            var value = String(line.dropFirst(5))
                            if value.first == " " { value.removeFirst() }
                            dataLines.append(value)
                        }
                    }
                    for try await byte in bytes {
                        try Task.checkCancellation()
                        if previousByteWasCarriageReturn {
                            previousByteWasCarriageReturn = false
                            if byte == 0x0A { continue }
                        }
                        if byte == 0x0D {
                            processLine()
                            previousByteWasCarriageReturn = true
                        } else if byte == 0x0A {
                            processLine()
                        } else {
                            lineBytes.append(byte)
                        }
                    }
                    try Task.checkCancellation()
                    if !lineBytes.isEmpty { processLine() }
                    if !dataLines.isEmpty { continuation.yield(dataLines.joined(separator: "\n")) }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch let error as URLError where error.code == .cancelled {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    private static func isContextLengthError(_ body: Data) -> Bool {
        guard let envelope = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return false }
        let error = envelope["error"] as? [String: Any] ?? envelope
        if error["code"] as? String == "context_length_exceeded" { return true }
        let message = (error["message"] as? String)?.lowercased() ?? ""
        return message.contains("maximum context length")
            || (message.contains("prompt") && message.contains("maximum model length"))
    }
}

public enum LMStudioError: Error, LocalizedError, Sendable {
    case invalidBaseURL
    case insecureBaseURL
    case http(status: Int, message: String)
    case emptyCompletion(provider: String, model: String, finishReason: String?, promptEstimate: Int, contextLength: Int, maxTokens: Int?, promptTokens: Int, completionTokens: Int, reasoningCharacters: Int)
    case providerStreamError(String)
    case insufficientContext(required: Int, available: Int)
    case providerContextExceeded
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL: return "Enter a valid model provider URL."
        case .insecureBaseURL: return "Use HTTPS for remote model providers; plaintext HTTP is limited to loopback."
        case .http(let status, let message): return "Model provider HTTP \(status): \(message)"
        case .emptyCompletion(let provider, let model, let finishReason, let promptEstimate, let contextLength, let maxTokens, let promptTokens, let completionTokens, let reasoningCharacters):
            let budget = maxTokens.map { "context_length=\(contextLength), max_tokens=\($0)" } ?? "max_tokens=server default"
            return "\(provider) model \(model) returned no text (finish_reason=\(finishReason ?? "unknown"), prompt_estimate=\(promptEstimate), \(budget), prompt_tokens=\(promptTokens), completion_tokens=\(completionTokens), reasoning_characters=\(reasoningCharacters))."
        case .providerStreamError(let message): return "Model provider stream error: \(message)"
        case .insufficientContext(let required, let available): return "The prompt requires about \(required) tokens, but the context budget is \(available). Reduce the chunk size or increase the context length."
        case .providerContextExceeded: return "The model provider rejected the prompt because it exceeded the model context."
        case .invalidResponse: return "The model provider returned an unreadable response."
        }
    }
}

public struct LoadedModelInstance: Decodable, Sendable {
    public var id: String
    public var config: ModelConfiguration
}

public struct ModelConfiguration: Decodable, Sendable {
    public var contextLength: Int?
    enum CodingKeys: String, CodingKey { case contextLength = "context_length" }
}

public struct LMStudioModel: Decodable, Identifiable, Sendable {
    public var key: String
    public var displayName: String
    public var type: String
    public var loadedInstances: [LoadedModelInstance]
    public var maxModelLength: Int?
    public var id: String { key }

    public init(key: String, displayName: String, type: String = "llm", loadedInstances: [LoadedModelInstance] = [], maxModelLength: Int? = nil) {
        self.key = key
        self.displayName = displayName
        self.type = type
        self.loadedInstances = loadedInstances
        self.maxModelLength = maxModelLength
    }

    enum CodingKeys: String, CodingKey {
        case key, type
        case displayName = "display_name"
        case loadedInstances = "loaded_instances"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(String.self, forKey: .key)
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? key
        type = try container.decodeIfPresent(String.self, forKey: .type) ?? "llm"
        loadedInstances = try container.decodeIfPresent([LoadedModelInstance].self, forKey: .loadedInstances) ?? []
    }
}

public struct ChatResult: Sendable {
    public var content: String
    public var reasoning: String
    public var finishReason: String?
    public var promptTokens: Int
    public var completionTokens: Int

    public init(content: String, reasoning: String, finishReason: String?, promptTokens: Int = 0, completionTokens: Int = 0) {
        self.content = content
        self.reasoning = reasoning
        self.finishReason = finishReason
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
    }
}

public struct LMStudioClient: Sendable {
    public var baseURL: String
    public var apiToken: String
    public var provider: ModelProvider
    private let transport: any LMStudioTransport

    public init(baseURL: String, apiToken: String = "", provider: ModelProvider = .lmStudio, transport: any LMStudioTransport = URLSessionTransport()) {
        self.baseURL = baseURL
        self.apiToken = apiToken
        self.provider = provider
        self.transport = transport
    }

    public func models() async throws -> [LMStudioModel] {
        switch provider {
        case .lmStudio:
            let response = try await request(path: "/api/v1/models", method: "GET")
            struct ModelList: Decodable { var models: [LMStudioModel] }
            return try JSONDecoder().decode(ModelList.self, from: response.data).models
        case .glmCodingPlan:
            return [LMStudioModel(key: "glm-5.3-flash", displayName: "GLM-5.3-Flash")]
        case .vllm:
            let response = try await request(path: "models", method: "GET")
            struct ModelList: Decodable {
                struct Model: Decodable {
                    var id: String
                    var maxModelLength: Int?

                    enum CodingKeys: String, CodingKey {
                        case id
                        case maxModelLength = "max_model_len"
                    }

                    init(from decoder: Decoder) throws {
                        let container = try decoder.container(keyedBy: CodingKeys.self)
                        id = try container.decode(String.self, forKey: .id)
                        maxModelLength = try? container.decode(Int.self, forKey: .maxModelLength)
                    }
                }
                var data: [Model]
            }
            let cards = try JSONDecoder().decode(ModelList.self, from: response.data).data
            var models: [String: LMStudioModel] = [:]
            for card in cards where models[card.id]?.maxModelLength == nil {
                let length = card.maxModelLength.flatMap { $0 > 0 ? $0 : nil }
                models[card.id] = LMStudioModel(key: card.id, displayName: card.id, maxModelLength: length)
            }
            return models.values.sorted { $0.key < $1.key }
        }
    }

    @discardableResult
    public func load(model: String, contextLength: Int) async throws -> String {
        guard provider == .lmStudio else { return model }
        let response = try await request(path: "/api/v1/models/load", method: "POST", body: ["model": model, "context_length": contextLength])
        struct LoadResult: Decodable { var instanceID: String; enum CodingKeys: String, CodingKey { case instanceID = "instance_id" } }
        return try JSONDecoder().decode(LoadResult.self, from: response.data).instanceID
    }

    public func unload(instanceID: String) async throws {
        guard provider == .lmStudio else { return }
        _ = try await request(path: "/api/v1/models/unload", method: "POST", body: ["instance_id": instanceID])
    }

    public func chat(
        model: String,
        prompt: ChatPrompt,
        temperature: Double,
        maxTokens: Int?,
        contextLength: Int,
        reasoningEffort: String? = nil,
        plannerReasoning: PlannerReasoning = .standard,
        thinkingTokenBudget: Int = 0,
        responseSchema: [String: Any]? = nil,
        allowEmptyContent: Bool = false,
        streamPreview: Bool = false,
        onDelta: (@Sendable (String, String) -> Void)? = nil
    ) async throws -> ChatResult {
        let promptEstimate = estimateTokens(prompt.system + "\n" + prompt.user)
        let boundedTokens: Int?
        if provider == .vllm && maxTokens == nil {
            // vLLM knows the token count after applying the model's chat template.
            boundedTokens = nil
        } else {
            let required = promptEstimate + 256 + 512
            guard contextLength >= required else {
                throw LMStudioError.insufficientContext(required: required, available: contextLength)
            }
            let available = contextLength - promptEstimate - 256
            boundedTokens = min(maxTokens ?? available, available)
        }
        var body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": prompt.system],
                ["role": "user", "content": prompt.user]
            ],
            "temperature": temperature,
            "stream": true
        ]
        if let boundedTokens { body["max_tokens"] = boundedTokens }
        let planningEffort = plannerReasoning.supported(by: provider)
        let chatPath: String
        switch provider {
        case .lmStudio:
            body["stream_options"] = ["include_usage": true]
            if planningEffort != .standard {
                body["reasoning_effort"] = planningEffort.rawValue
            } else if let reasoningEffort {
                body["reasoning_effort"] = reasoningEffort
            }
            if let responseSchema { body["response_format"] = ["type": "json_schema", "json_schema": responseSchema] }
            chatPath = "/v1/chat/completions"
        case .glmCodingPlan:
            body["thinking"] = ["type": planningEffort == .off ? "disabled" : "enabled"]
            if responseSchema != nil { body["response_format"] = ["type": "json_object"] }
            chatPath = "chat/completions"
        case .vllm:
            body["stream_options"] = ["include_usage": true]
            if planningEffort == .off {
                body["reasoning_effort"] = "none"
                body["chat_template_kwargs"] = ["enable_thinking": false]
            } else {
                if planningEffort != .standard { body["reasoning_effort"] = planningEffort.rawValue }
                if thinkingTokenBudget > 0 { body["thinking_token_budget"] = thinkingTokenBudget }
            }
            if let responseSchema { body["response_format"] = ["type": "json_schema", "json_schema": responseSchema] }
            chatPath = "chat/completions"
        }
        let request = try makeRequest(path: chatPath, method: "POST", body: body)
        var content = ""
        var reasoning = ""
        var reasoningCharacters = 0
        let clock = ContinuousClock()
        var nextPreview = clock.now
        var pendingContent = ""
        var pendingReasoning = ""
        func flushPreview() {
            if !pendingReasoning.isEmpty {
                onDelta?("reasoning", String(pendingReasoning.suffix(StreamPreviewLimits.reasoning)))
                pendingReasoning = ""
            }
            if !pendingContent.isEmpty {
                onDelta?("content", String(pendingContent.suffix(StreamPreviewLimits.content)))
                pendingContent = ""
            }
            nextPreview = clock.now + .milliseconds(125)
        }
        func accumulate(_ delta: String, in buffer: inout String, limit: Int) {
            buffer += delta
            if buffer.utf8.count > limit * 8 { buffer = String(buffer.suffix(limit)) }
        }
        defer { if streamPreview { flushPreview() } }
        var finishReason: String?
        var promptTokens = 0
        var completionTokens = 0
        var receivedChoice = false
        for try await event in transport.stream(request) {
            try Task.checkCancellation()
            if event == "[DONE]" { break }
            guard let data = event.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let providerError = object["error"] {
                let errorObject = providerError as? [String: Any] ?? [:]
                var details: [String] = []
                if let type = errorObject["type"] as? String,
                   type.range(of: "^[A-Za-z0-9_.-]{1,80}$", options: .regularExpression) != nil {
                    details.append("type=\(type)")
                }
                if let code = errorObject["code"] as? NSNumber {
                    details.append("code=\(code.stringValue)")
                } else if let code = errorObject["code"] as? String,
                          code.range(of: "^[A-Za-z0-9_.-]{1,32}$", options: .regularExpression) != nil {
                    details.append("code=\(code)")
                }
                let summary = "\(provider.displayName) model \(sanitizedDiagnostic(model)) returned an SSE error object"
                throw LMStudioError.providerStreamError(details.isEmpty ? summary : "\(summary) (\(details.joined(separator: ", "))).")
            }
            if let usage = object["usage"] as? [String: Any] {
                promptTokens = usage["prompt_tokens"] as? Int ?? promptTokens
                completionTokens = usage["completion_tokens"] as? Int ?? completionTokens
            }
            guard let choices = object["choices"] as? [[String: Any]], let choice = choices.first else { continue }
            if let reason = choice["finish_reason"] as? String { finishReason = reason }
            guard let delta = choice["delta"] as? [String: Any] else { continue }
            receivedChoice = true
            if let value = delta["content"] as? String, !value.isEmpty {
                let beginning = content.isEmpty
                content += value
                if streamPreview {
                    accumulate(value, in: &pendingContent, limit: StreamPreviewLimits.content)
                    if beginning { flushPreview() }
                } else {
                    onDelta?("content", value)
                }
            }
            let thinking = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String)
            if let thinking, !thinking.isEmpty {
                if streamPreview {
                    reasoningCharacters += thinking.count
                    accumulate(thinking, in: &pendingReasoning, limit: StreamPreviewLimits.reasoning)
                } else {
                    reasoning += thinking
                    onDelta?("reasoning", thinking)
                }
            }
            if streamPreview && clock.now >= nextPreview { flushPreview() }
        }
        try Task.checkCancellation()
        if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let hasValidProbeResult = allowEmptyContent && receivedChoice && finishReason != nil
                && (!reasoning.isEmpty || reasoningCharacters > 0 || promptTokens > 0 || completionTokens > 0)
            if hasValidProbeResult {
                return ChatResult(content: content, reasoning: reasoning, finishReason: finishReason, promptTokens: promptTokens, completionTokens: completionTokens)
            }
            throw LMStudioError.emptyCompletion(
                provider: provider.displayName,
                model: sanitizedDiagnostic(model),
                finishReason: finishReason.map(sanitizedDiagnostic),
                promptEstimate: promptEstimate,
                contextLength: contextLength,
                maxTokens: boundedTokens,
                promptTokens: promptTokens,
                completionTokens: completionTokens,
                reasoningCharacters: streamPreview ? reasoningCharacters : reasoning.count
            )
        }
        return ChatResult(content: content, reasoning: reasoning, finishReason: finishReason, promptTokens: promptTokens, completionTokens: completionTokens)
    }

    public func testConnection() async throws -> [LMStudioModel] {
        guard provider == .glmCodingPlan else { return try await models() }
        _ = try await chat(
            model: "glm-5.3-flash",
            prompt: ChatPrompt(system: "Reply with OK.", user: "Connection test."),
            temperature: 1,
            maxTokens: 16,
            contextLength: 1_024,
            reasoningEffort: "max",
            allowEmptyContent: true
        )
        return [LMStudioModel(key: "glm-5.3-flash", displayName: "GLM-5.3-Flash")]
    }

    private func request(path: String, method: String, body: [String: Any]? = nil) async throws -> HTTPPayload {
        let request = try makeRequest(path: path, method: method, body: body)
        let response = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            var message = String(data: response.data, encoding: .utf8) ?? "Request failed"
            if !apiToken.isEmpty { message = message.replacingOccurrences(of: apiToken, with: "[REDACTED]") }
            message = WorkspaceDiaryStore.redact(message)
            throw LMStudioError.http(status: response.statusCode, message: message)
        }
        return response
    }

    private func makeRequest(path: String, method: String, body: [String: Any]? = nil) throws -> URLRequest {
        guard let root = URL(string: baseURL),
              let scheme = root.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = root.host?.lowercased(),
              root.user == nil, root.password == nil, root.query == nil, root.fragment == nil else { throw LMStudioError.invalidBaseURL }
        guard scheme == "https" || Self.isLoopbackHost(host) else { throw LMStudioError.insecureBaseURL }
        guard var components = URLComponents(url: root, resolvingAgainstBaseURL: false) else { throw LMStudioError.invalidBaseURL }
        if provider == .lmStudio {
            components.path = path
        } else {
            var prefix = components.percentEncodedPath
            while prefix.hasSuffix("/") { prefix.removeLast() }
            if provider == .vllm && !prefix.hasSuffix("/v1") { prefix += "/v1" }
            components.percentEncodedPath = prefix + "/" + path
        }
        guard let url = components.url else { throw LMStudioError.invalidBaseURL }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !apiToken.isEmpty { request.setValue("Bearer \(apiToken)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        let normalized = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if normalized == "localhost" || normalized == "localhost." || normalized == "::1" { return true }
        let octets = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4, octets[0] == "127" else { return false }
        return octets.dropFirst().allSatisfy { UInt8($0) != nil }
    }

    private func estimateTokens(_ text: String) -> Int {
        TranslationTextMetrics.estimatedTokens(text)
    }

    private func sanitizedDiagnostic(_ value: String) -> String {
        let withoutCredential = apiToken.isEmpty ? value : value.replacingOccurrences(of: apiToken, with: "[REDACTED]")
        return WorkspaceDiaryStore.redact(withoutCredential)
    }
}

public enum ModelScheduler {
    public static func prepare(role: String, settings: AppSettings, client: LMStudioClient) async throws {
        guard settings.provider == .lmStudio else { return }
        let isController = role == "controller"
        let requestedModel = isController ? settings.effectiveControllerModel : settings.effectiveTranslatorModel
        let contextLength = isController ? settings.controllerContext : settings.effectiveTranslatorContext
        let models = try await client.models()
        if settings.modelStrategy == .swap {
            let otherModel = isController ? settings.effectiveTranslatorModel : settings.effectiveControllerModel
            if otherModel != requestedModel {
                let otherInstances = models.first(where: { $0.key == otherModel })?.loadedInstances ?? []
                for instance in otherInstances { try await client.unload(instanceID: instance.id) }
            }
        }
        let instances = models.first(where: { $0.key == requestedModel })?.loadedInstances ?? []
        if instances.contains(where: { ($0.config.contextLength ?? 0) >= contextLength }) { return }
        for instance in instances { try await client.unload(instanceID: instance.id) }
        try await client.load(model: requestedModel, contextLength: contextLength)
    }
}
