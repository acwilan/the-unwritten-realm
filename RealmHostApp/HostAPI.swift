import Foundation

struct HostCredentials: Codable, Sendable {
    let endpoint: URL
    let token: String

    init(endpoint: String, token: String) throws {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              let url = parts.url else {
            throw HostAPIError.input("Enter a private HTTPS base URL without credentials, a query, or a fragment.")
        }
        guard token.utf8.count == 64, token.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) else { throw HostAPIError.input("Enter the 64-character hexadecimal host token.") }
        self.endpoint = url
        self.token = token
    }
}

struct HostStatus: Decodable, Sendable {
    enum Phase: String, Decodable, Sendable { case idle, starting, running, stopping }

    struct Session: Decodable, Sendable {
        let id: UUID
        let campaignID: UUID
        let name: String
        let definitionID: String?
        let language: String
        let provider: String
        let revision: UInt64
        let advertising: Bool
        let connectedPlayers: Int
        let pendingPlayers: Int
    }

    let state: Phase
    let session: Session?
}

struct HostCatalog: Decodable, Sendable {
    struct Definition: Decodable, Identifiable, Sendable {
        let id: String
        let title: String
        let bundled: Bool
    }

    struct Save: Decodable, Identifiable, Sendable {
        let id: UUID
        let name: String
        let definitionID: String?
    }

    let definitions: [Definition]
    let saves: [Save]
}

struct HostPlayers: Decodable, Sendable {
    struct Pending: Decodable, Identifiable, Sendable {
        let id: UUID
        let name: String
    }

    struct Admitted: Decodable, Identifiable, Sendable {
        let id: UUID
        let name: String
        let connected: Bool
        let characterID: UUID?
        let characterName: String?
    }

    let pending: [Pending]
    let admitted: [Admitted]
}

struct HostStart: Encodable, Sendable {
    var definitionID: String?
    var name: String?
    var language: String?
    var difficulty: String?
    var maxPlayers: Int?
    var provider: String?
    var fallback: String?
}

struct HostResume: Encodable, Sendable {
    let saveID: UUID
    var provider: String?
    var fallback: String?
}

enum HostPlayerAction: String, CaseIterable, Sendable { case approve, reject, kick }

struct HostImport: Sendable {
    let id: String
    let bytes: Data

    init(url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = 1_048_576
        let bytes = try file.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw HostAPIError.input("Campaign JSON must be at most 1 MiB.") }
        struct DefinitionID: Decodable { let id: String }
        guard let definition = try? JSONDecoder().decode(DefinitionID.self, from: bytes) else {
            throw HostAPIError.input("Choose a campaign JSON file with a definition ID.")
        }
        let id = definition.id.utf8
        guard (1...64).contains(id.count), id.first != 45, id.last != 45,
              id.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else {
            throw HostAPIError.input("Use a definition ID made of lowercase letters, digits, and internal hyphens.")
        }
        self.id = definition.id
        self.bytes = bytes
    }
}

enum HostAPIError: LocalizedError {
    case input(String)
    case http(Int, String?, String?)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .input(let message): message
        case .invalidResponse: "The endpoint returned an unexpected response."
        case .http(401, _, _): "The host rejected the token. Enter the current token to reconnect."
        case .http(300...399, _, _): "The endpoint redirected the request. Enter the final HTTPS base URL."
        case .http(let status, _, let message): message ?? "The host returned HTTP \(status)."
        }
    }
}

final class HostRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

final class HostAPI: Sendable {
    private let credentials: HostCredentials
    private let session: URLSession

    init(_ credentials: HostCredentials, configuration: URLSessionConfiguration = .ephemeral) {
        self.credentials = credentials
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration, delegate: HostRedirectPolicy(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func status() async throws -> HostStatus { try await get(["status"]) }
    func catalog() async throws -> HostCatalog { try await get(["campaigns"]) }
    func players(_ session: UUID) async throws -> HostPlayers {
        try await get(["sessions", session.uuidString, "players"])
    }

    func start(_ input: HostStart) async throws -> HostStatus {
        try await decode("POST", ["sessions"], body: JSONEncoder().encode(input), expected: 201)
    }

    func resume(_ input: HostResume) async throws -> HostStatus {
        try await decode("POST", ["sessions", "resume"], body: JSONEncoder().encode(input), expected: 201)
    }

    func putDefinition(_ id: String, bytes: Data) async throws {
        _ = try await request("PUT", ["campaigns", id], body: bytes, expected: 204)
    }

    func deleteDefinition(_ id: String) async throws {
        _ = try await request("DELETE", ["campaigns", id], expected: 204)
    }

    func playerAction(_ action: HostPlayerAction, session: UUID, player: UUID) async throws {
        _ = try await request("POST", ["sessions", session.uuidString, "players", player.uuidString, action.rawValue],
                              expected: 204)
    }

    func checkpoint(_ session: UUID) async throws {
        _ = try await request("POST", ["sessions", session.uuidString, "save"], expected: 204)
    }

    func stop(_ session: UUID) async throws {
        _ = try await request("DELETE", ["sessions", session.uuidString], expected: 204)
    }

    private func get<T: Decodable>(_ path: [String]) async throws -> T {
        try await decode("GET", path, body: nil, expected: 200)
    }

    private func decode<T: Decodable>(_ method: String, _ path: [String], body: Data?, expected: Int) async throws -> T {
        let data = try await request(method, path, body: body, expected: expected)
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw HostAPIError.invalidResponse }
    }

    private func request(_ method: String, _ path: [String], body: Data? = nil, expected: Int) async throws -> Data {
        let url = (["v1"] + path).reduce(credentials.endpoint) { $0.appending(component: $1) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(credentials.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw HostAPIError.invalidResponse }
        guard response.statusCode == expected else {
            struct Payload: Decodable { let code: String; let message: String }
            let payload = try? JSONDecoder().decode(Payload.self, from: data)
            throw HostAPIError.http(response.statusCode, payload?.code, payload?.message)
        }
        return data
    }
}
