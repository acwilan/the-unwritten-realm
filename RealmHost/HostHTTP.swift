import CryptoKit
import Darwin
import Foundation
import Hummingbird

enum HostHTTP {
    static let defaultPort = 8741
    static let bodyLimit = 1_048_576

    static func serve(_ options: HostOptions) async throws {
        let token = try HostToken.load(options.values["--token-file"])
        _ = try HostLog(options: options)
        guard let port = Int(options.values["--port"] ?? String(defaultPort)), (1...65535).contains(port) else {
            throw HostFailure.invalid("Use a port between 1 and 65535.")
        }
        let management = HostManagement(options: options)
        let router = Router()
        router.middlewares.add(Authorization(digest: Data(SHA256.hash(data: Data(token.utf8)))))
        router.get("/v1/status") { _, _ in try json(await management.status()) }
        router.get("/v1/campaigns") { _, _ in try json(await management.campaigns()) }
        router.put("/v1/campaigns/:id") { request, context in
            let id = try context.parameters.require("id")
            try await management.upsert(body(request), id: id)
            return Response(status: .noContent)
        }
        router.delete("/v1/campaigns/:id") { _, context in
            try await management.delete(context.parameters.require("id"))
            return Response(status: .noContent)
        }
        router.post("/v1/sessions") { request, _ in
            try json(await management.start(decode(StartCampaign.self, request)), status: .created)
        }
        router.post("/v1/sessions/resume") { request, _ in
            try json(await management.resume(decode(ResumeCampaign.self, request)), status: .created)
        }
        router.get("/v1/sessions/:id/players") { _, context in
            try json(await management.players(uuid(context.parameters.require("id"))))
        }
        router.post("/v1/sessions/:id/players/:playerId/:action") { _, context in
            guard let action = ManagementPlayerAction(rawValue: try context.parameters.require("action")) else {
                throw HostFailure.missing("Unknown player action.")
            }
            try await management.playerAction(action, player: uuid(context.parameters.require("playerId")),
                                              session: uuid(context.parameters.require("id")))
            return Response(status: .noContent)
        }
        router.post("/v1/sessions/:id/save") { _, context in
            try await management.checkpoint(uuid(context.parameters.require("id")))
            return Response(status: .noContent)
        }
        router.delete("/v1/sessions/:id") { _, context in
            try await management.stop(uuid(context.parameters.require("id")))
            return Response(status: .noContent)
        }

        let app = Application(router: router, server: .http1(configuration: .init(idleTimeout: .seconds(30))),
                              configuration: .init(address: .hostname("127.0.0.1", port: port)))
        do {
            try await app.runService()
        } catch {
            try? await management.shutdown()
            throw error
        }
        try await management.shutdown()
    }

    private static func uuid(_ value: String) throws -> UUID {
        guard let id = UUID(uuidString: value) else { throw HostFailure.invalid("Expected a UUID.") }
        return id
    }

    private static func body(_ request: Request) async throws -> Data {
        let type = request.headers[.contentType]?.split(separator: ";").first?
            .trimmingCharacters(in: .whitespaces).lowercased()
        guard type == "application/json" else {
            throw APIError(status: .unsupportedMediaType, code: "unsupported_media_type", message: "Send application/json.")
        }
        let buffer = try await request.body.collect(upTo: bodyLimit)
        return Data(buffer.readableBytesView)
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ request: Request) async throws -> T {
        let data = try await body(request)
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw HostFailure.invalid("Invalid JSON request fields.") }
    }

    private static func json<T: Encodable>(_ value: T, status: HTTPResponse.Status = .ok) throws -> Response {
        let data = try JSONEncoder().encode(value)
        return Response(status: status, headers: [.contentType: "application/json"], body: .init(byteBuffer: .init(bytes: data)))
    }

    private struct APIError: Error {
        let status: HTTPResponse.Status
        let code: String
        let message: String

        struct Payload: Encodable {
            let code: String
            let message: String
        }

        var response: Response {
            (try? json(Payload(code: code, message: message), status: status)) ?? Response(status: status)
        }

        init(status: HTTPResponse.Status, code: String, message: String) {
            self.status = status
            self.code = code
            self.message = message
        }

        init(_ error: any Error) {
            switch error {
            case let error as APIError: self = error
            case HostFailure.invalid:
                self.init(status: .badRequest, code: "invalid_request", message: "The request failed validation.")
            case HostFailure.missing:
                self.init(status: .notFound, code: "not_found", message: "The requested resource was not found.")
            case HostFailure.conflict:
                self.init(status: .conflict, code: "conflict", message: "The operation conflicts with the current host state.")
            case HostFailure.unavailable:
                self.init(status: .serviceUnavailable, code: "unavailable", message: "The requested provider or discovery service is unavailable.")
            case let error as any HTTPResponseError where error.status == .contentTooLarge:
                self.init(status: .contentTooLarge, code: "body_too_large", message: "Request bodies are limited to 1 MiB.")
            case let error as HTTPError where error.status == .notFound:
                self.init(status: .notFound, code: "not_found", message: "The requested route was not found.")
            default:
                self.init(status: .internalServerError, code: "internal_error", message: "The host could not complete the operation.")
            }
        }
    }

    private struct Authorization: RouterMiddleware {
        let digest: Data

        func handle(_ request: Request, context: BasicRequestContext,
                    next: (Request, BasicRequestContext) async throws -> Response) async throws -> Response {
            var response: Response
            if let header = request.headers[.authorization],
               header.utf8.count == 71, header.prefix(7).lowercased() == "bearer ",
               matches(Data(SHA256.hash(data: Data(header.dropFirst(7).utf8)))) {
                do {
                    var request = request
                    _ = try await request.collectBody(upTo: bodyLimit)
                    response = try await next(request, context)
                } catch {
                    response = APIError(error).response
                }
            } else {
                response = APIError(status: .unauthorized, code: "unauthorized", message: "A valid bearer token is required.").response
                response.headers[.wwwAuthenticate] = "Bearer"
            }
            if response.status == .unauthorized || response.status == .contentTooLarge {
                response.headers[.connection] = "close"
            }
            response.headers[.cacheControl] = "no-store"
            return response
        }

        private func matches(_ candidate: Data) -> Bool {
            zip(digest, candidate).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
        }
    }
}

enum HostToken {
    static func load(_ path: String?) throws -> String {
        guard let path else { throw HostFailure.invalid("Specify a token file with --token-file.") }
        let expanded = (path as NSString).expandingTildeInPath
        let fd = open(expanded, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw HostFailure.invalid("Could not open the token file.") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o7777 == 0o600, info.st_uid == geteuid(),
              let bytes = try file.read(upToCount: 67), bytes.count <= 66,
              let value = String(data: bytes, encoding: .utf8) else {
            throw HostFailure.invalid("Use a regular token file owned by the current user with mode 0600.")
        }
        let token = value.trimmingCharacters(in: .newlines)
        guard token.utf8.count == 64,
              token.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            throw HostFailure.invalid("The token file must contain a 32-byte token encoded as 64 hexadecimal characters.")
        }
        return token
    }
}
