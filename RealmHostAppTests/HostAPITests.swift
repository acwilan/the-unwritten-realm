import Foundation
import Synchronization
import XCTest
@testable import RealmHostApp

final class HostAPITests: XCTestCase {
    private let sessionID = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
    private let playerID = UUID(uuidString: "10000000-0000-0000-0000-000000000002")!
    private let saveID = UUID(uuidString: "10000000-0000-0000-0000-000000000003")!

    func testReadRoutes() async throws {
        let status = try await client("GET", "/status", 200, response: #"{"state":"idle"}"#).status()
        XCTAssertEqual(status.state, .idle)
        let catalog = try await client("GET", "/campaigns", 200, response:
            """
            {"definitions":[{"id":"forest","title":"Forest","bundled":false}],
             "saves":[{"id":"\(saveID)","name":"Save","definitionID":"forest"}]}
            """).catalog()
        XCTAssertEqual(catalog.definitions.first?.id, "forest")
        XCTAssertEqual(catalog.saves.first?.id, saveID)
        let players = try await client("GET", "/sessions/\(sessionID)/players", 200, response:
            """
            {"pending":[{"id":"\(playerID)","name":"Player"}],"admitted":[]}
            """).players(sessionID)
        XCTAssertEqual(players.pending.first?.id, playerID)
    }

    func testStartAndResumeRequestBodies() async throws {
        let running = """
        {"state":"running","session":{"id":"\(sessionID)","campaignID":"\(saveID)",
         "name":"Forest","language":"en","provider":"deterministic","revision":0,"advertising":true,
         "connectedPlayers":0,"pendingPlayers":0}}
        """
        let start = try client("POST", "/sessions", 201, response: running, json: [
            "definitionID": "forest", "name": "Friday", "language": "es", "difficulty": "difficult",
            "maxPlayers": 2, "provider": "foundation-models", "fallback": "deterministic"
        ])
        let result = try await start.start(.init(definitionID: "forest", name: "Friday", language: "es",
                                                 difficulty: "difficult", maxPlayers: 2,
                                                 provider: "foundation-models", fallback: "deterministic"))
        XCTAssertEqual(result.session?.id, sessionID)

        let defaults = try client("POST", "/sessions", 201, response: running, json: [:])
        _ = try await defaults.start(.init())

        let resume = try client("POST", "/sessions/resume", 201, response: running, json: ["saveID": saveID.uuidString])
        let resumed = try await resume.resume(.init(saveID: saveID))
        XCTAssertEqual(resumed.session?.campaignID, saveID)
    }

    func testEmptyMutationResponses() async throws {
        let bytes = Data(#"{ "id": "forest" }"#.utf8)
        try await client("PUT", "/campaigns/forest", 204, bytes: bytes).putDefinition("forest", bytes: bytes)
        try await client("DELETE", "/campaigns/forest", 204).deleteDefinition("forest")
        for action in HostPlayerAction.allCases {
            let path = "/sessions/\(sessionID)/players/\(playerID)/\(action.rawValue)"
            try await client("POST", path, 204).playerAction(action, session: sessionID, player: playerID)
        }
        try await client("POST", "/sessions/\(sessionID)/save", 204).checkpoint(sessionID)
        try await client("DELETE", "/sessions/\(sessionID)", 204).stop(sessionID)
    }

    func testHTTPFailuresPreserveStatusAndCode() async throws {
        let unauthorized = try client("GET", "/status", 401,
                                      response: #"{"code":"unauthorized","message":"Token required"}"#)
        do {
            _ = try await unauthorized.status()
            XCTFail("Expected unauthorized")
        } catch HostAPIError.http(401, "unauthorized", "Token required") {}

        let conflict = try client("DELETE", "/sessions/\(sessionID)", 409,
                                  response: #"{"code":"conflict","message":"Session changed"}"#)
        do {
            try await conflict.stop(sessionID)
            XCTFail("Expected conflict")
        } catch HostAPIError.http(409, "conflict", "Session changed") {}
    }

    func testMalformedResponse() async throws {
        let api = try client("GET", "/status", 200, response: #"{"unexpected":true}"#)
        do {
            _ = try await api.status()
            XCTFail("Expected invalid response")
        } catch HostAPIError.invalidResponse {}
    }

    func testRedirectIsRejected() async throws {
        let destination = URL(string: "https://elsewhere.example/v1/status")!
        let api = try client("GET", "/status", 302, headers: ["Location": destination.absoluteString])
        do {
            _ = try await api.status()
            XCTFail("Expected redirect error")
        } catch HostAPIError.http(302, _, _) {}

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: destination)
        let response = HTTPURLResponse(url: destination, statusCode: 302, httpVersion: nil, headerFields: nil)!
        let redirect = await HostRedirectPolicy().urlSession(session, task: task, willPerformHTTPRedirection: response,
                                                            newRequest: URLRequest(url: destination))
        XCTAssertNil(redirect)
    }

    func testTimeoutDoesNotRetryMutation() async throws {
        let count = Mutex(0)
        let api = try client("POST", "/sessions", 201, json: [:], failure: .timedOut) {
            count.withLock { $0 += 1 }
        }
        do {
            _ = try await api.start(.init())
            XCTFail("Expected timeout")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        XCTAssertEqual(count.withLock { $0 }, 1)
    }

    @MainActor func testSavedConnectionRoundTrip() async throws {
        let previous = try HostKeychain.load()
        defer {
            if let previous { try? HostKeychain.save(previous) }
            else { try? HostKeychain.forget() }
        }
        let credentials = try HostCredentials(endpoint: "https://realm.example", token: String(repeating: "a", count: 64))
        try HostKeychain.save(credentials)
        let restored = try XCTUnwrap(HostKeychain.load())
        XCTAssertEqual(restored.endpoint, credentials.endpoint)
        XCTAssertEqual(restored.token, credentials.token)
        let rotated = try HostCredentials(endpoint: "https://realm.example", token: String(repeating: "b", count: 64))
        try HostKeychain.save(rotated)
        XCTAssertEqual(try HostKeychain.load()?.token, rotated.token)
        try HostKeychain.forget()
        XCTAssertNil(try HostKeychain.load())
    }

    func testCampaignImportKeepsOriginalBytesAndLimitsSize() throws {
        let path = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let original = Data(#"{ "id" : "low-tide" }"#.utf8)
        try original.write(to: path)
        let imported = try HostImport(url: path)
        XCTAssertEqual(imported.id, "low-tide")
        XCTAssertEqual(imported.bytes, original)
        try Data(#"{"id":"../other"}"#.utf8).write(to: path)
        XCTAssertThrowsError(try HostImport(url: path))
        try Data(repeating: 32, count: 1_048_577).write(to: path)
        XCTAssertThrowsError(try HostImport(url: path))
    }

    func testCredentialsRequireHTTPSAndRejectURLCredentials() throws {
        let token = String(repeating: "A", count: 64)
        XCTAssertThrowsError(try HostCredentials(endpoint: "http://host.example", token: token))
        XCTAssertThrowsError(try HostCredentials(endpoint: "https://user@host.example", token: token))
        XCTAssertThrowsError(try HostCredentials(endpoint: "https://host.example", token: "invalid"))
        let credentials = try HostCredentials(endpoint: "https://host.example", token: "\(token)\n")
        XCTAssertEqual(credentials.token, token)
    }

    private func client(_ method: String, _ path: String, _ status: Int, response: String = "",
                        headers: [String: String] = [:], bytes: Data? = nil, json: [String: any Sendable]? = nil,
                        failure: URLError.Code? = nil, onRequest: @escaping @Sendable () -> Void = {}) throws -> HostAPI {
        let host = "\(UUID().uuidString.lowercased()).example"
        let credentials = try HostCredentials(endpoint: "https://\(host)/private", token: String(repeating: "a", count: 64))
        StubProtocol.handlers.withLock {
            $0[host] = { request in
                onRequest()
                XCTAssertEqual(request.httpMethod, method)
                XCTAssertEqual(request.url?.path, "/private/v1" + path)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + credentials.token)
                if bytes != nil || json != nil {
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
                    let body = try Self.body(request)
                    if let bytes { XCTAssertEqual(body, bytes) }
                    if let json {
                        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? NSDictionary)
                        XCTAssertEqual(decoded, json as NSDictionary)
                    }
                } else {
                    XCTAssertNil(request.value(forHTTPHeaderField: "Content-Type"))
                }
                if let failure { throw URLError(failure) }
                let url = try XCTUnwrap(request.url)
                let http = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers))
                return (http, Data(response.utf8))
            }
        }
        addTeardownBlock { _ = StubProtocol.handlers.withLock { $0.removeValue(forKey: host) } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return HostAPI(credentials, configuration: config)
    }

    private static func body(_ request: URLRequest) throws -> Data {
        if let data = request.httpBody { return data }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}

private final class StubProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    static let handlers = Mutex<[String: Handler]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let handler = try XCTUnwrap(Self.handlers.withLock { $0[request.url?.host ?? ""] })
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
