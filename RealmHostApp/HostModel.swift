import Foundation
import Observation

@MainActor @Observable
final class HostModel {
    enum Page: String, CaseIterable, Identifiable {
        case session = "Session", players = "Players", campaigns = "Campaigns", connection = "Connection"
        var id: Self { self }

        var icon: String {
            switch self {
            case .session: "server.rack"
            case .players: "person.2"
            case .campaigns: "books.vertical"
            case .connection: "link"
            }
        }
    }

    enum Scope { case status, players, catalog }

    var page: Page? = .session
    var endpoint = ""
    var token = ""
    var message: String?
    var launchPresented = false
    private(set) var status: HostStatus?
    private(set) var catalog: HostCatalog?
    private(set) var players: HostPlayers?
    private(set) var changing = false
    private(set) var hasSavedHost = false
    private var reading = false
    private var api: HostAPI?
    private var savedEndpoint = ""

    var connected: Bool { api != nil }
    var canConfigure: Bool { !changing && !reading }
    var canChange: Bool { connected && !changing && !reading }
    var running: HostStatus.Session? { status?.state == .running ? status?.session : nil }

    init() {
        do {
            if let saved = try HostKeychain.load() {
                hasSavedHost = true
                savedEndpoint = saved.endpoint.absoluteString
                endpoint = savedEndpoint
                api = HostAPI(saved)
            }
        } catch { message = error.localizedDescription }
    }

    func connect() async {
        guard !changing, !reading else { return }
        changing = true
        defer { changing = false }
        do {
            let credentials = try HostCredentials(endpoint: endpoint, token: token)
            let client = HostAPI(credentials)
            let verified = try await client.status()
            try HostKeychain.save(credentials)
            clearSnapshots()
            api = client
            status = verified
            hasSavedHost = true
            savedEndpoint = credentials.endpoint.absoluteString
            endpoint = savedEndpoint
            token = ""
            page = .session
        } catch { report(error, disconnectOnUnauthorized: false) }
    }

    func forget() {
        guard !changing, !reading else { return }
        do {
            try HostKeychain.forget()
            api = nil
            hasSavedHost = false
            clearSnapshots()
            savedEndpoint = ""
            endpoint = ""
            token = ""
            page = .session
        } catch { report(error) }
    }

    func refresh(_ scope: Scope) async {
        while reading || changing {
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return }
        }
        guard let api, !Task.isCancelled else { return }
        reading = true
        defer { reading = false }
        do { try await load(scope, with: api) }
        catch {
            guard !Task.isCancelled else { return }
            invalidate(scope)
            report(error)
        }
    }

    func apply(_ scope: Scope, action: (HostAPI) async throws -> Void) async -> Bool {
        guard let api, canChange else { return false }
        changing = true
        defer { changing = false }
        var succeeded = false
        var failure: String?
        do {
            try await action(api)
            succeeded = true
        } catch {
            failure = error.localizedDescription
            report(error)
        }
        if connected {
            do { try await load(scope, with: api) }
            catch {
                invalidate(scope)
                report(error)
                if let failure, connected, let refreshError = message {
                    message = "\(failure) Refresh failed: \(refreshError)"
                }
            }
        }
        return succeeded
    }

    // Refresh status before fetching a roster so each snapshot belongs to the current session.
    private func load(_ scope: Scope, with api: HostAPI) async throws {
        if scope == .catalog {
            catalog = try await api.catalog()
            return
        }
        let current = try await api.status()
        if current.session?.id != status?.session?.id { players = nil }
        status = current
        if scope == .players {
            if let id = running?.id { players = try await api.players(id) }
            else { players = nil }
        }
    }

    private func invalidate(_ scope: Scope) {
        switch scope {
        case .catalog: catalog = nil
        case .players, .status: status = nil; players = nil
        }
    }

    private func clearSnapshots() {
        status = nil
        players = nil
        catalog = nil
    }

    private func report(_ error: Error, disconnectOnUnauthorized: Bool = true) {
        guard !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
        if disconnectOnUnauthorized, case HostAPIError.http(401, _, _) = error {
            launchPresented = false
            api = nil
            clearSnapshots()
            token = ""
            endpoint = savedEndpoint
            page = .connection
        }
        message = error.localizedDescription
    }
}
