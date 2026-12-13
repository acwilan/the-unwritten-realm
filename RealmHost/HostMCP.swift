import Foundation
import MCP

enum HostMCP {
    private struct Operation: Sendable {
        let tool: Tool
        let method: String
        let path: [String]
        let body: Body

        enum Body: Sendable { case none, arguments, definition }

        init(_ name: String, _ description: String, _ method: String, _ path: [String],
             properties: [String: Value] = [:], required: [String] = [], body: Body = .none,
             destructive: Bool = false) {
            self.method = method
            self.path = path
            self.body = body
            tool = Tool(
                name: "realm_" + name, description: description,
                inputSchema: ["type": "object", "properties": .object(properties),
                              "required": .array(required.map(Value.string)), "additionalProperties": false],
                annotations: .init(readOnlyHint: method == "GET", destructiveHint: destructive,
                                   idempotentHint: method == "GET" || method == "PUT", openWorldHint: false)
            )
        }
    }

    private static let operations: [Operation] = {
        let uuid: Value = ["type": "string", "format": "uuid"]
        let slug: Value = ["type": "string", "pattern": "^[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?$"]
        let provider: Value = ["type": "string", "enum": ["foundation-models", "deterministic"]]
        let fallback: Value = ["type": "string", "enum": ["deterministic"]]
        let session = ["sessionID": uuid]
        let sessions = ["sessions", ":sessionID"]
        return [
            Operation("status", "Read host and active session status.", "GET", ["status"]),
            Operation("list_campaigns", "List campaign definitions and saved campaigns.", "GET", ["campaigns"]),
            Operation("upsert_campaign", "Install or replace a custom campaign definition supplied as JSON.",
                      "PUT", ["campaigns", ":definitionID"],
                      properties: ["definitionID": slug, "definition": ["type": "object"]],
                      required: ["definitionID", "definition"], body: .definition, destructive: true),
            Operation("delete_campaign", "Delete a custom campaign definition. Existing saves are retained.",
                      "DELETE", ["campaigns", ":definitionID"], properties: ["definitionID": slug],
                      required: ["definitionID"], destructive: true),
            Operation("start_campaign", "Start a new campaign with manual player approval.", "POST", ["sessions"],
                      properties: ["definitionID": slug, "name": ["type": "string"],
                                   "language": ["type": "string", "enum": ["en", "es", "pt", "fr", "de", "it"]],
                                   "difficulty": ["type": "string", "enum": ["easy", "difficult"]],
                                   "maxPlayers": ["type": "integer", "minimum": 1], "provider": provider, "fallback": fallback],
                      body: .arguments),
            Operation("resume_campaign", "Resume a saved campaign with manual player approval.", "POST", ["sessions", "resume"],
                      properties: ["saveID": uuid, "provider": provider, "fallback": fallback],
                      required: ["saveID"], body: .arguments),
            Operation("list_players", "List pending and admitted players for this session.", "GET", sessions + ["players"],
                      properties: session, required: ["sessionID"]),
            Operation("checkpoint", "Write a checkpoint of the current campaign.", "POST", sessions + ["save"],
                      properties: session, required: ["sessionID"]),
            Operation("stop_session", "Checkpoint, stop discovery, and disconnect players from this session.",
                      "DELETE", sessions, properties: session, required: ["sessionID"], destructive: true)
        ] + ManagementPlayerAction.allCases.map { action in
            Operation(action.rawValue + "_player", "\(action.rawValue.capitalized) the identified player in this session.",
                      "POST", sessions + ["players", ":playerID", action.rawValue],
                      properties: ["sessionID": uuid, "playerID": uuid], required: ["sessionID", "playerID"],
                      destructive: action != .approve)
        }
    }()

    static func run(_ options: HostOptions) async throws {
        let token = try HostToken.load(options.values["--token-file"])
        let base = try endpoint(options.values["--api-url"] ?? "http://127.0.0.1:\(HostHTTP.defaultPort)")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let client = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { client.invalidateAndCancel() }

        let server = Server(name: "realm-host", version: "1.0.0", capabilities: .init(tools: .init(listChanged: false)))
        await server.withMethodHandler(ListTools.self) { _ in
            .init(tools: operations.map(\.tool))
        }
        await server.withMethodHandler(CallTool.self) { call in
            guard let operation = operations.first(where: { $0.tool.name == call.name }) else {
                return failure("unknown_tool", "Unknown Realm Host tool.")
            }
            do {
                let request = try request(for: operation, arguments: call.arguments ?? [:], base: base, token: token)
                let (data, response) = try await client.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    return failure("invalid_response", "The host did not return an HTTP response.")
                }
                if http.statusCode == 204 {
                    return .init(content: [.text(text: "Operation completed.", annotations: nil, _meta: nil)], structuredContent: .object(["ok": true]))
                }
                guard (200..<300).contains(http.statusCode) else {
                    let error = try? JSONDecoder().decode(RemoteError.self, from: data)
                    return failure(error?.code ?? "http_error", error?.message ?? "Host returned HTTP \(http.statusCode).")
                }
                let result = try JSONDecoder().decode(Value.self, from: data)
                guard case .object(let fields) = result else {
                    return failure("invalid_response", "Expected a JSON object from the host.")
                }
                return .init(content: [.text(text: String(decoding: data, as: UTF8.self), annotations: nil, _meta: nil)],
                             structuredContent: .object(fields))
            } catch let error as HostFailure {
                return failure("invalid_arguments", error.localizedDescription)
            } catch {
                let message = operation.method == "GET"
                    ? "Could not read the host response."
                    : "Could not confirm the result. Check the host state before retrying."
                return failure("request_failed", message)
            }
        }
        try await server.start(transport: StdioTransport())
        await server.waitUntilCompleted()
    }

    private static func endpoint(_ input: String) throws -> URL {
        guard let components = URLComponents(string: input), let host = components.host?.lowercased(),
              !host.isEmpty, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil, let url = components.url else {
            throw HostFailure.invalid("Use an API URL without credentials, query parameters, or a fragment.")
        }
        let local = host == "127.0.0.1" || host == "::1" || host == "[::1]"
        guard components.scheme == "https" || (components.scheme == "http" && local) else {
            throw HostFailure.invalid("Use HTTPS for a remote API URL, or HTTP with a loopback IP.")
        }
        return url
    }

    private static func request(for operation: Operation, arguments: [String: Value], base: URL, token: String) throws -> URLRequest {
        var url = base.appendingPathComponent("v1")
        for segment in operation.path {
            if segment.hasPrefix(":") {
                let key = String(segment.dropFirst())
                guard case .string(let value) = arguments[key] else { throw HostFailure.invalid("Missing \(key).") }
                let valid = key == "definitionID" ? CoopCampaignDefinition.isValidID(value) : UUID(uuidString: value) != nil
                guard valid else { throw HostFailure.invalid("Invalid \(key).") }
                url.appendPathComponent(value)
            } else {
                url.appendPathComponent(segment)
            }
        }
        var request = URLRequest(url: url)
        request.httpMethod = operation.method
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch operation.body {
        case .none: break
        case .arguments:
            request.httpBody = try JSONEncoder().encode(arguments)
        case .definition:
            guard case .object(let definition) = arguments["definition"] else {
                throw HostFailure.invalid("Provide the definition as a JSON object.")
            }
            request.httpBody = try JSONEncoder().encode(definition)
        }
        if let body = request.httpBody {
            guard body.count <= HostHTTP.bodyLimit else { throw HostFailure.invalid("Request bodies are limited to 1 MiB.") }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private static func failure(_ code: String, _ message: String) -> CallTool.Result {
        .init(content: [.text(text: message, annotations: nil, _meta: nil)], structuredContent: .object(["code": .string(code), "message": .string(message)]), isError: true)
    }

    private struct RemoteError: Decodable {
        let code: String
        let message: String
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
