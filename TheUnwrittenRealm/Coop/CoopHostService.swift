import Foundation

public struct CoopAdmissionRequest: Sendable {
    public let id: CoopPlayerID
    public let name: String
    fileprivate let peer: CoopPeerID
}

public struct CoopHostStatus: Sendable {
    public let campaign: CoopCampaignState
    public let pending: [CoopAdmissionRequest]
    public let connectedPlayers: Set<CoopPlayerID>
    public let advertising: Bool
}

public enum CoopHostActivity: Sendable {
    case changed(String)
    case failed(String)
    case unavailable(String)
    case stopped
}

/// A campaign and its journal, ready to supply to a host runtime.
public struct CoopHostCampaign: Sendable {
    public let state: CoopCampaignState
    public let events: [CommittedCoopEvent]

    public static func create(difficulty: CampaignDifficulty = .easy, language: AppLanguage = .english,
                              dedicated: Bool, store: JSONCoopCampaignJournalStore? = nil) throws -> Self {
        let campaign = Self(state: CoopStarterCampaign.make(difficulty: difficulty, dedicated: dedicated, language: language),
                            events: [CoopStarterCampaign.openingEvent(language: language)])
        try campaign.initialize(store: store)
        return campaign
    }

    public static func restore(from store: JSONCoopCampaignJournalStore) throws -> Self? {
        guard let saved = try store.restore() else { return nil }
        return Self(state: saved.state, events: saved.events)
    }

    public func initialize(store: JSONCoopCampaignJournalStore?) throws {
        guard let store else { return }
        guard !FileManager.default.fileExists(atPath: store.snapshotURL.path),
              !FileManager.default.fileExists(atPath: store.journalURL.path) else {
            throw CoopRuntimeError("A campaign already exists at this save location.")
        }
        try store.append(events)
        try store.saveSnapshot(state)
    }
}

/// Coordinates the session. Only the runtime can mutate campaign state.
public actor CoopHostService {
    public let sessionID: UUID
    public nonisolated let activities: AsyncStream<CoopHostActivity>
    private let activity: AsyncStream<CoopHostActivity>.Continuation
    private let runtime: HostGameRuntime
    private let transport: any CoopGameTransport
    private let localPlayer: CoopPlayerID?
    private let capacity: Int
    private let autoApprove: Bool
    private var listener: Task<Void, Never>?
    private var livePeers: Set<CoopPeerID> = []
    private var bindings: [CoopPeerID: CoopPlayerID] = [:]
    private var pending: [CoopPlayerID: CoopAdmissionRequest] = [:]
    private var admitting: [CoopPlayerID: CoopPeerID] = [:]
    private var kicked: Set<CoopPlayerID> = []
    private var advertising = false
    private var stopping = false
    private var activeOperations = 0

    public init(sessionID: UUID = UUID(), runtime: HostGameRuntime, transport: any CoopGameTransport, localPlayer: CoopPlayerID? = nil,
                capacity: Int, autoApprove: Bool = false) {
        self.sessionID = sessionID
        self.runtime = runtime
        self.transport = transport
        self.localPlayer = localPlayer
        self.capacity = capacity
        self.autoApprove = autoApprove
        (activities, activity) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
    }

    public func startDiscovery() async throws {
        guard !stopping else { throw CoopRuntimeError("The session has stopped.") }
        guard !advertising else { return }
        if listener == nil {
            listener = Task { [weak self, transport] in
                for await event in transport.events {
                    guard let self else { return }
                    await self.handle(event)
                }
            }
        }
        advertising = true
        do {
            try await transport.startHosting()
            guard !stopping, advertising else { return }
            activity.yield(.changed("Advertising local session; waiting for players"))
        } catch {
            advertising = false
            throw error
        }
    }

    public func stopDiscovery() async {
        advertising = false
        await transport.stopDiscovery()
    }

    public func status() async -> CoopHostStatus {
        let campaign = await runtime.snapshot()
        return CoopHostStatus(campaign: campaign, pending: pending.values.sorted { $0.id.uuidString < $1.id.uuidString },
                              connectedPlayers: Set(bindings.values).union(localPlayer.map { [$0] } ?? []), advertising: advertising)
    }

    public func projection(for player: CoopPlayerID?) async -> CoopStateProjection {
        await runtime.projection(for: player)
    }

    public func approve(_ player: CoopPlayerID) async throws {
        guard !stopping, let request = pending.removeValue(forKey: player), livePeers.contains(request.peer),
              bindings[request.peer] == nil, admitting[player] == nil,
              !admitting.values.contains(request.peer) else {
            throw CoopRuntimeError("No active admission request for that player.")
        }
        admitting[player] = request.peer
        activeOperations += 1
        defer {
            admitting.removeValue(forKey: player)
            activeOperations -= 1
        }
        do {
            _ = try await runtime.admitPlayer(displayName: request.name, playerID: player, peerID: request.peer, capacity: capacity)
            guard !stopping, livePeers.contains(request.peer), !kicked.contains(player) else { return }
            bindings[request.peer] = player
            activity.yield(.changed("Approved player \(player)"))
            await synchronize()
        } catch {
            await send(.admissionNotice(reason: error.localizedDescription), to: request.peer)
            activity.yield(.changed("Admission failed for player \(player)"))
            throw error
        }
    }

    public func reject(_ player: CoopPlayerID) async throws {
        guard let request = pending.removeValue(forKey: player) else { throw CoopRuntimeError("No pending request for that player.") }
        await send(.admissionNotice(reason: "The host declined your request."), to: request.peer)
        activity.yield(.changed("Rejected player \(player)"))
    }

    public func kick(_ player: CoopPlayerID) async throws {
        guard let peer = bindings.first(where: { $0.value == player })?.key else {
            throw CoopRuntimeError("That player is not connected.")
        }
        kicked.insert(player)
        bindings.removeValue(forKey: peer)
        await send(.admissionNotice(reason: "The host removed you from this session."), to: peer)
        activity.yield(.changed("Removed player \(player)"))
    }

    public func submitLocal(_ submission: CoopPlayerIntentSubmission) async throws -> CoopHostResponse {
        guard !stopping, localPlayer == submission.playerID else { throw CoopRuntimeError("There is no local player for this command.") }
        return await resolve(submission)
    }

    public func claimLocal(_ character: CoopCharacterID) async throws {
        guard !stopping, let localPlayer else { throw CoopRuntimeError("There is no local player.") }
        try await claim(character, for: localPlayer, commandID: UUID())
    }

    public func save() async throws {
        try await runtime.save()
        activity.yield(.changed("Saved campaign checkpoint"))
    }

    public func stop(grace: Duration = .seconds(5)) async throws {
        guard !stopping else { return }
        stopping = true
        await stopDiscovery()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: grace)
        while activeOperations > 0, clock.now < deadline {
            do { try await clock.sleep(for: .milliseconds(25)) }
            catch { break }
        }
        listener?.cancel()
        listener = nil
        do {
            try await runtime.close()
        } catch {
            await finish()
            throw error
        }
        await finish()
    }

    private func finish() async {
        bindings.removeAll()
        pending.removeAll()
        livePeers.removeAll()
        await transport.disconnect()
        activity.yield(.stopped)
        activity.finish()
    }

    private func handle(_ event: CoopTransportEvent) async {
        switch event {
        case .connected(let peer):
            if !stopping { livePeers.insert(peer) }
        case .disconnected(let peer):
            livePeers.remove(peer)
            pending = pending.filter { $0.value.peer != peer }
            if let player = bindings.removeValue(forKey: peer) {
                activity.yield(.changed("Disconnected player \(player)"))
            }
        case .received(let peer, let bytes):
            guard !stopping, livePeers.contains(peer), bytes.count <= 16_384,
                  let envelope = try? CoopWireCodec.decode(bytes), envelope.protocolVersion == 1 else { return }
            await receive(envelope.payload, from: peer)
        case .failed(let reason):
            advertising = false
            activity.yield(.unavailable(reason))
        case .discovered, .lost:
            break
        }
    }

    private func receive(_ message: CoopTransportMessage, from peer: CoopPeerID) async {
        switch message {
        case .joinRequest(let displayName, let player, let version):
            guard version == 1, player != localPlayer, !kicked.contains(player),
                  admitting[player] == nil, !admitting.values.contains(peer), !bindings.values.contains(player), bindings[peer] == nil,
                  pending[player] == nil, !pending.values.contains(where: { $0.peer == peer }) else { return }
            let name = String(displayName.filter { !$0.isNewline && !$0.isControlCharacter }.prefix(64))
            pending[player] = CoopAdmissionRequest(id: player, name: name.isEmpty ? "Player" : name, peer: peer)
            activity.yield(.changed("Admission requested by player \(player)"))
            if autoApprove {
                do { try await approve(player) }
                catch { activity.yield(.changed(error.localizedDescription)) }
            }
        case .intent(let submission):
            guard bindings[peer] == submission.playerID else { return }
            let result = await resolve(submission)
            guard bindings[peer] == submission.playerID else { return }
            await send(.hostResponse(result), to: peer)
        case .characterClaim(let player, let character, let commandID):
            guard bindings[peer] == player else { return }
            do {
                try await claim(character, for: player, commandID: commandID)
            } catch {
                let projection = await runtime.projection(for: player)
                guard bindings[peer] == player else { return }
                await send(.hostResponse(CoopHostResponse(accepted: false, reason: error.localizedDescription, projection: projection)), to: peer)
            }
        case .resyncRequest:
            guard let player = bindings[peer] else { return }
            let projection = await runtime.projection(for: player)
            guard bindings[peer] == player else { return }
            await send(.stateProjection(projection), to: peer)
        default:
            break
        }
    }

    private func claim(_ character: CoopCharacterID, for player: CoopPlayerID, commandID: UUID) async throws {
        activeOperations += 1
        defer { activeOperations -= 1 }
        _ = try await runtime.claimCharacter(playerID: player, characterID: character, commandID: commandID)
        activity.yield(.changed("Assigned character \(character) to player \(player)"))
        await synchronize()
    }

    private func resolve(_ submission: CoopPlayerIntentSubmission) async -> CoopHostResponse {
        activeOperations += 1
        defer { activeOperations -= 1 }
        let result = await runtime.receive(submission)
        if result.accepted, !result.duplicate {
            activity.yield(.changed("Committed turn \(submission.commandID)"))
            await synchronize()
        }
        return result
    }

    private func synchronize() async {
        activity.yield(.changed("Campaign updated"))
        for (peer, player) in bindings {
            let projection = await runtime.projection(for: player)
            guard bindings[peer] == player else { continue }
            await send(.stateProjection(projection), to: peer)
        }
    }

    private func send(_ message: CoopTransportMessage, to peer: CoopPeerID) async {
        do {
            let envelope = CoopWireEnvelope(sessionID: sessionID, senderPeerID: transport.peerID, payload: message)
            try await transport.send(CoopWireCodec.encode(envelope), to: .peers([peer]), reliability: .reliable)
        } catch {
            activity.yield(.failed("Transport send failed: \(error.localizedDescription)"))
        }
    }
}

private extension Character {
    var isControlCharacter: Bool {
        unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}
