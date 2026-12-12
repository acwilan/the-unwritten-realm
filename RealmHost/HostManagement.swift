import Foundation

struct StartCampaign: Decodable {
    let definitionID: String?
    let name: String?
    let language: AppLanguage?
    let difficulty: CampaignDifficulty?
    let maxPlayers: Int?
    let provider: HostProvider?
    let fallback: HostProvider?
}

struct ResumeCampaign: Decodable {
    let saveID: UUID
    let provider: HostProvider?
    let fallback: HostProvider?
}

enum ManagementPlayerAction: String, CaseIterable {
    case approve, reject, kick
}

actor HostManagement {
    enum Phase: String, Encodable {
        case idle, starting, running, stopping
    }

    struct Status: Encodable {
        let state: Phase
        var session: SessionStatus?
    }

    struct SessionStatus: Encodable {
        let id: UUID
        let campaignID: UUID
        let name: String
        let definitionID: String?
        let language: AppLanguage
        let provider: HostProvider
        let revision: UInt64
        let advertising: Bool
        let connectedPlayers: Int
        let pendingPlayers: Int

        init(_ session: DedicatedSession, snapshot: CoopHostStatus) {
            id = session.service.sessionID
            campaignID = session.campaignID
            name = session.name
            definitionID = session.definitionID
            language = session.language
            provider = session.provider
            revision = snapshot.campaign.revision
            advertising = snapshot.advertising
            connectedPlayers = snapshot.connectedPlayers.count
            pendingPlayers = snapshot.pending.count
        }
    }

    struct Campaigns: Encodable {
        struct Definition: Encodable {
            let id: String
            let title: String
            let bundled: Bool
        }

        let definitions: [Definition]
        let saves: [RealmHostCLI.SavedCampaign]
    }

    struct Players: Encodable {
        struct Pending: Encodable {
            let id: UUID
            let name: String
        }

        struct Admitted: Encodable {
            let id: UUID
            let name: String
            let connected: Bool
            let characterID: UUID?
            let characterName: String?
        }

        let pending: [Pending]
        let admitted: [Admitted]
    }

    private let options: HostOptions
    private let catalog: HostCampaignCatalog
    private let prepare: @Sendable (HostOptions) throws -> DedicatedSession
    private var phase = Phase.idle
    private var session: DedicatedSession?
    private var events: Task<Void, Never>?
    private var mutatingSession = false
    private var unavailableID: UUID?
    private var cleanup: Task<Void, Never>?

    init(options: HostOptions,
         prepare: @escaping @Sendable (HostOptions) throws -> DedicatedSession = { try RealmHostCLI.prepareSession($0) }) {
        self.options = options
        self.prepare = prepare
        catalog = HostCampaignCatalog(directory: options.directory)
    }

    func status() async -> Status {
        while phase == .running, let session {
            let snapshot = await session.service.status()
            if phase == .running, session.service.sessionID == self.session?.service.sessionID {
                return Status(state: .running, session: SessionStatus(session, snapshot: snapshot))
            }
        }
        return Status(state: phase)
    }

    func campaigns() throws -> Campaigns {
        let definitions = try catalog.list { _ in }.map {
            Campaigns.Definition(id: $0.id, title: $0.title, bundled: $0.id == CoopStarterCampaign.definitionID)
        }
        return Campaigns(definitions: definitions, saves: try RealmHostCLI.savedCampaigns(in: options.directory))
    }

    func upsert(_ definition: Data, id: String) throws {
        _ = try catalog.upsert(data: definition, expectedID: id)
    }

    func delete(_ id: String) throws {
        try catalog.delete(id)
    }

    func start(_ request: StartCampaign) async throws -> Status {
        var values = try hostingValues(provider: request.provider, fallback: request.fallback)
        values["--campaign"] = request.definitionID
        values["--name"] = request.name
        values["--language"] = request.language?.rawValue
        values["--difficulty"] = request.difficulty?.rawValue
        values["--max-players"] = request.maxPlayers.map(String.init)
        return try await launch(HostOptions(command: "start", values: values))
    }

    func resume(_ request: ResumeCampaign) async throws -> Status {
        var values = try hostingValues(provider: request.provider, fallback: request.fallback)
        values["--save"] = request.saveID.uuidString
        return try await launch(HostOptions(command: "resume", values: values))
    }

    private func hostingValues(provider: HostProvider?, fallback: HostProvider?) throws -> [String: String] {
        guard fallback != .foundationModels else { throw HostFailure.invalid("Fallback must be deterministic.") }
        var values = options.values.filter { ["--data-dir", "--verbosity", "--jsonl"].contains($0.key) }
        values["--provider"] = provider?.rawValue
        values["--fallback"] = fallback?.rawValue
        return values
    }

    private func launch(_ hostOptions: HostOptions) async throws -> Status {
        guard phase == .idle else { throw HostFailure.conflict("A session is active or changing state.") }
        phase = .starting
        do {
            let hosted = try prepare(hostOptions)
            let id = hosted.service.sessionID
            session = hosted
            events = hosted.observe { [weak self] _ in
                Task { await self?.discoveryFailed(id) }
            }
            do { try await hosted.service.startDiscovery() }
            catch { throw HostFailure.unavailable("Session discovery is unavailable.") }
            let snapshot = await hosted.service.status()
            guard snapshot.advertising, unavailableID != id else {
                throw HostFailure.unavailable("Session discovery is unavailable.")
            }
            phase = .running
            return Status(state: .running, session: SessionStatus(hosted, snapshot: snapshot))
        } catch {
            try? await finish()
            throw error
        }
    }

    func players(_ id: UUID) async throws -> Players {
        let hosted = try runningSession(id)
        let snapshot = await hosted.service.status()
        _ = try runningSession(id)
        let admitted = snapshot.campaign.party.players.values.sorted { $0.id.uuidString < $1.id.uuidString }
        return Players(
            pending: snapshot.pending.map { .init(id: $0.id, name: $0.name) },
            admitted: admitted.map { player in
                .init(id: player.id, name: player.displayName, connected: snapshot.connectedPlayers.contains(player.id),
                      characterID: player.characterID,
                      characterName: player.characterID.flatMap { snapshot.campaign.party.characters[$0]?.name })
            }
        )
    }

    func playerAction(_ action: ManagementPlayerAction, player: UUID, session id: UUID) async throws {
        let hosted = try beginMutation(id)
        defer { endMutation(id) }
        let snapshot = await hosted.service.status()
        let exists = action == .kick ? snapshot.connectedPlayers.contains(player) : snapshot.pending.contains { $0.id == player }
        guard exists else { throw HostFailure.missing("No matching player or admission request.") }
        do {
            switch action {
            case .approve: try await hosted.service.approve(player)
            case .reject: try await hosted.service.reject(player)
            case .kick: try await hosted.service.kick(player)
            }
        } catch is CoopRuntimeError {
            throw HostFailure.conflict("The player action could not be applied in the current session state.")
        }
    }

    func checkpoint(_ id: UUID) async throws {
        let hosted = try beginMutation(id)
        defer { endMutation(id) }
        try await hosted.service.save()
    }

    func stop(_ id: UUID) async throws {
        _ = try runningSession(id)
        guard !mutatingSession else { throw HostFailure.conflict("A session action is in progress.") }
        try await finish()
    }

    func shutdown() async throws {
        if let cleanup { await cleanup.value }
        if phase != .idle { try await finish() }
    }

    private func runningSession(_ id: UUID) throws -> DedicatedSession {
        guard let session, session.service.sessionID == id else { throw HostFailure.missing("Session not found.") }
        guard phase == .running, unavailableID != id else { throw HostFailure.conflict("The session is changing state.") }
        return session
    }

    private func beginMutation(_ id: UUID) throws -> DedicatedSession {
        let hosted = try runningSession(id)
        guard !mutatingSession else { throw HostFailure.conflict("A session action is in progress.") }
        mutatingSession = true
        return hosted
    }

    private func endMutation(_ id: UUID) {
        mutatingSession = false
        if unavailableID == id { scheduleCleanup() }
    }

    private func discoveryFailed(_ id: UUID) {
        guard session?.service.sessionID == id else { return }
        unavailableID = id
        if phase == .running, !mutatingSession { scheduleCleanup() }
    }

    private func scheduleCleanup() {
        phase = .stopping
        cleanup = Task { [weak self] in
            guard let self else { return }
            do { try await self.finish() }
            catch { FileHandle.standardError.write(Data("realm-host: session cleanup failed\n".utf8)) }
        }
    }

    private func finish() async throws {
        phase = .stopping
        defer {
            session?.releaseLocks()
            session = nil
            events = nil
            cleanup = nil
            unavailableID = nil
            phase = .idle
        }
        if let session {
            do { try await session.service.stop() }
            catch {
                await events?.value
                throw error
            }
        }
        await events?.value
    }
}
