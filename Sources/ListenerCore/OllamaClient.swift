import Foundation

/// Minimal client for Ollama's native chat API, which supports JSON-schema
/// constrained output (`format`) and disabling thinking-mode (`think`).
public struct OllamaClient: Sendable {
    public var baseURL: URL
    public var model: String
    public var requestTimeout: TimeInterval

    public enum ClientError: Error, LocalizedError {
        case serverUnreachable(String)
        case badResponse(String)

        public var errorDescription: String? {
            switch self {
            case .serverUnreachable(let url):
                return "Cannot reach the LLM server at \(url). Is Ollama running? (ollama serve)"
            case .badResponse(let detail):
                return "Unexpected LLM server response: \(detail)"
            }
        }
    }

    public init(
        baseURL: URL = URL(string: "http://localhost:11434")!,
        model: String = "qwen3:32b",
        requestTimeout: TimeInterval = 900
    ) {
        self.baseURL = baseURL
        self.model = model
        self.requestTimeout = requestTimeout
    }

    public func checkServer() async throws {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/version"))
        request.timeoutInterval = 5
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw ClientError.serverUnreachable(baseURL.absoluteString)
            }
        } catch {
            throw ClientError.serverUnreachable(baseURL.absoluteString)
        }
    }

    /// Send a chat request. When `schema` (a JSON-schema object) is provided the
    /// response is constrained to it. Returns the assistant message content.
    public func chat(
        system: String,
        user: String,
        schema: [String: Any]? = nil,
        temperature: Double = 0.2,
        think: Bool = false
    ) async throws -> String {
        var body: [String: Any] = [
            "model": model,
            "stream": false,
            "think": think,
            "options": ["temperature": temperature],
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        if let schema {
            body["format"] = schema
        }

        var request = URLRequest(url: baseURL.appendingPathComponent("api/chat"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = requestTimeout
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let detail = String(data: data, encoding: .utf8)?.prefix(300) ?? "?"
            throw ClientError.badResponse("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0): \(detail)")
        }

        guard
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let message = json["message"] as? [String: Any],
            var content = message["content"] as? String
        else {
            throw ClientError.badResponse("missing message.content")
        }

        // Older Ollama versions ignore `think: false`; strip any think block.
        if let range = content.range(of: "</think>") {
            content = String(content[range.upperBound...])
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
