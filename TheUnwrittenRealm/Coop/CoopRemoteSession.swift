import Foundation

/// One remote connection. Create a fresh instance and transport when reconnecting.
@MainActor
final class CoopRemoteSession {
    enum Event {
        case discoveryChanged
        case awaitingAdmission
        case projection(CoopStateProjection)
        case response(CoopHostResponse)
        case admissionNotice(String)
        case disconnected
        case failure(String)
    }

    let events: AsyncStream<Event>
    private let output: AsyncStream<Event>.Continuation
    private let transport: any CoopGameTransport
    private let playerID: CoopPlayerID
    private let displayName: String
    private var task: Task<Void, Never>?
    private var host: CoopPeerID?
    private var connected = false
    private var stopped = false
    private(set) var peers: [CoopPeerID: String] = [:]
    private(set) var projection: CoopStateProjection?

    init(transport: any CoopGameTransport, playerID: CoopPlayerID, displayName: String) {
        self.transport = transport
        self.playerID = playerID
        self.displayName = displayName
        (events, output) = AsyncStream.makeStream()
    }

    func browse() async throws {
        guard task == nil, !stopped else { return }
        let incoming = transport.events
        task = Task { [weak self] in
            for await event in incoming {
                guard let self, !Task.isCancelled, !self.stopped else { return }
                await self.receive(event)
            }
            guard let self, !Task.isCancelled, !self.stopped else { return }
            self.clearConnection()
            self.output.yield(.disconnected)
        }
        try await transport.startBrowsing()
    }

    func invite(_ peer: CoopPeerID) async throws {
        guard !stopped, host == nil else { throw CoopRuntimeError("A host is already selected.") }
        host = peer
        do { try await transport.invite(peerID: peer) }
        catch {
            clearConnection()
            throw error
        }
    }

    func claim(_ character: CoopCharacterID, commandID: UUID = UUID()) async throws {
        guard projection != nil else { throw CoopRuntimeError("The host has not approved this player.") }
        try await send(.characterClaim(playerID: playerID, characterID: character, commandID: commandID))
    }

    func submit(_ text: String, commandID: UUID = UUID()) async throws {
        guard let projection else { throw CoopRuntimeError("The host has not approved this player.") }
        try await send(.intent(CoopPlayerIntentSubmission(commandID: commandID, campaignID: projection.campaignID,
            playerID: playerID, baseRevision: projection.revision, text: text)))
    }

    func stop() async {
        stopped = true
        task?.cancel()
        clearConnection()
        output.finish()
        await transport.disconnect()
    }

    private func clearConnection() {
        host = nil
        connected = false
        projection = nil
    }

    private func send(_ payload: CoopTransportMessage) async throws {
        guard !stopped, connected, let host else { throw CoopRuntimeError("The host is disconnected.") }
        let envelope = CoopWireEnvelope(sessionID: projection?.campaignID ?? UUID(), senderPeerID: transport.peerID, payload: payload)
        try await transport.send(CoopWireCodec.encode(envelope), to: .peers([host]), reliability: .reliable)
    }

    private func receive(_ event: CoopTransportEvent) async {
        switch event {
        case .discovered(let peer, let name):
            peers[peer] = name
            output.yield(.discoveryChanged)
        case .lost(let peer):
            peers.removeValue(forKey: peer)
            output.yield(.discoveryChanged)
        case .failed(let reason):
            output.yield(.failure(reason))
        case .connected(let peer) where peer == host && !connected:
            connected = true
            output.yield(.awaitingAdmission)
            do { try await send(.joinRequest(displayName: displayName, playerID: playerID, protocolVersion: 1)) }
            catch { output.yield(.failure(error.localizedDescription)) }
        case .disconnected(let peer) where peer == host:
            clearConnection()
            output.yield(.disconnected)
        case .received(let peer, let data) where peer == host && connected:
            // Older v1 iOS hosts generate a fresh envelope session ID per message.
            // The selected transport peer and projection campaign identify this connection.
            guard let envelope = try? CoopWireCodec.decode(data), envelope.protocolVersion == 1 else { return }
            switch envelope.payload {
            case .stateProjection(let update):
                guard update.party.players[playerID]?.approved == true else { return }
                apply(update)
            case .hostResponse(let response) where projection?.campaignID == response.projection.campaignID:
                apply(response.projection)
                output.yield(.response(response))
            case .admissionNotice(let reason):
                clearConnection()
                output.yield(.admissionNotice(reason))
            default:
                break
            }
        default:
            break
        }
    }

    private func apply(_ update: CoopStateProjection) {
        guard projection == nil || projection?.campaignID == update.campaignID,
              update.revision >= (projection?.revision ?? 0), update != projection else { return }
        projection = update
        output.yield(.projection(update))
    }
}
