import Foundation
import SwiftUI

@MainActor
public final class CoopModeSession: ObservableObject {
    @Published public private(set) var state: CoopCampaignState?
    @Published public private(set) var projection: CoopStateProjection?
    @Published public private(set) var isHost = false
    @Published public private(set) var isBrowsing = false
    @Published public private(set) var discoveredPeers: [CoopPeerID] = []
    @Published public private(set) var pendingPlayers: [CoopPlayerID: String] = [:]
    @Published public private(set) var isProcessing = false
    @Published public private(set) var foundationModelAvailability = FoundationModelStatus.current
    @Published public var errorMessage: String?

    public private(set) var localPlayerID: CoopPlayerID
    private let installationID: CoopPlayerID
    private var service: CoopHostService?
    private var transport: (any CoopGameTransport)?
    private var eventTask: Task<Void, Never>?
    private var hostPeerID: CoopPeerID?
    private var peerNames: [CoopPeerID: String] = [:]

    public init(localPlayerID: CoopPlayerID? = nil) {
        let id = localPlayerID ?? (try? CoopInstallationIdentity().installationID) ?? UUID()
        installationID = id
        self.localPlayerID = id
    }

    public func host(difficulty: CampaignDifficulty = .easy) {
        stop()
        let campaign = CoopStarterCampaign.make(difficulty: difficulty)
        localPlayerID = CoopStarterCampaign.hostPlayerID
        state = campaign
        isHost = true
        let ai = GameSession.defaultAI()
        let runtime = HostGameRuntime(state: campaign,
            interpreter: FallbackCoopInterpreter(primary: AIProviderCoopInterpreter(provider: ai), fallback: DeterministicCoopInterpreter()),
            narrator: AIProviderCoopNarrator(provider: ai), initialEvents: [CoopStarterCampaign.openingEvent])
        let service = CoopHostService(runtime: runtime, transport: makeTransport(), localPlayer: localPlayerID, capacity: 6)
        self.service = service
        projection = CoopStateProjection(state: campaign, playerID: localPlayerID, events: [CoopStarterCampaign.openingEvent])
        eventTask = Task { [weak self] in
            do {
                try await service.startDiscovery()
                for await activity in service.activities {
                    guard let self, self.service === service else { return }
                    switch activity {
                    case .failed(let message), .unavailable(let message): self.errorMessage = message
                    default: break
                    }
                    await self.refresh(service)
                }
            } catch {
                if self?.service === service { self?.errorMessage = error.localizedDescription }
            }
        }
    }

    public func browse() {
        stop()
        isBrowsing = true
        let transport = makeTransport()
        self.transport = transport
        eventTask = Task { [weak self] in
            do {
                try await transport.startBrowsing()
                for await event in transport.events {
                    guard let self, self.transport === transport else { return }
                    await self.handle(event, using: transport)
                }
            } catch {
                if self?.transport === transport { self?.errorMessage = error.localizedDescription }
            }
        }
    }

    public func displayName(for peer: CoopPeerID) -> String { peerNames[peer] ?? peer }

    public func invite(_ peer: CoopPeerID) {
        guard let transport else { return }
        hostPeerID = peer
        Task {
            do { try await transport.invite(peerID: peer) }
            catch { if self.transport === transport { errorMessage = error.localizedDescription } }
        }
    }

    public func approve(_ player: CoopPlayerID) {
        guard let service else { return }
        Task {
            do { try await service.approve(player) }
            catch { if self.service === service { errorMessage = error.localizedDescription } }
        }
    }

    public func submit(_ text: String) {
        guard let projection, !isProcessing, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let submission = CoopPlayerIntentSubmission(campaignID: projection.campaignID, playerID: localPlayerID,
                                                    baseRevision: projection.revision, text: text)
        if let service {
            isProcessing = true
            Task {
                do {
                    let response = try await service.submitLocal(submission)
                    guard self.service === service else { return }
                    isProcessing = false
                    if !response.accepted { errorMessage = response.reason }
                } catch {
                    guard self.service === service else { return }
                    isProcessing = false
                    errorMessage = error.localizedDescription
                }
            }
        } else {
            sendToHost(.intent(submission), campaign: projection.campaignID)
        }
    }

    public func claim(_ character: CoopCharacterID) {
        guard let projection else { return }
        if let service {
            Task {
                do { try await service.claimLocal(character) }
                catch { if self.service === service { errorMessage = error.localizedDescription } }
            }
        } else {
            sendToHost(.characterClaim(playerID: localPlayerID, characterID: character, commandID: UUID()), campaign: projection.campaignID)
        }
    }

    public func stop() {
        eventTask?.cancel()
        eventTask = nil
        if let service { Task { try? await service.stop() } }
        if let transport { Task { await transport.disconnect() } }
        service = nil
        transport = nil
        state = nil
        projection = nil
        localPlayerID = installationID
        isHost = false
        isBrowsing = false
        isProcessing = false
        discoveredPeers = []
        peerNames = [:]
        pendingPlayers = [:]
        hostPeerID = nil
    }

    private func refresh(_ service: CoopHostService) async {
        let status = await service.status()
        let currentProjection = await service.projection(for: localPlayerID)
        guard self.service === service else { return }
        state = status.campaign
        pendingPlayers = Dictionary(uniqueKeysWithValues: status.pending.map { ($0.id, $0.name) })
        apply(currentProjection)
    }

    private func makeTransport() -> any CoopGameTransport {
        #if targetEnvironment(simulator)
        return LoopbackCoopTransport()
        #elseif canImport(MultipeerConnectivity)
        return MultipeerGameTransport(displayName: "Unwritten Realm \(UUID().uuidString.prefix(4))")
        #else
        return LoopbackCoopTransport()
        #endif
    }

    private func sendToHost(_ message: CoopTransportMessage, campaign: UUID) {
        guard let transport, let hostPeerID else { return }
        Task {
            do { try await send(message, campaign: campaign, to: hostPeerID, using: transport) }
            catch { if self.transport === transport { errorMessage = error.localizedDescription } }
        }
    }

    private func send(_ message: CoopTransportMessage, campaign: UUID, to peer: CoopPeerID, using transport: any CoopGameTransport) async throws {
        let envelope = CoopWireEnvelope(sessionID: campaign, senderPeerID: transport.peerID, payload: message)
        try await transport.send(CoopWireCodec.encode(envelope), to: .peers([peer]), reliability: .reliable)
    }

    private func handle(_ event: CoopTransportEvent, using transport: any CoopGameTransport) async {
        switch event {
        case .discovered(let peer, let name):
            if peerNames.updateValue(name, forKey: peer) == nil { discoveredPeers.append(peer) }
        case .lost(let peer):
            discoveredPeers.removeAll { $0 == peer }
            peerNames.removeValue(forKey: peer)
        case .failed(let message):
            errorMessage = message
        case .connected(let peer) where peer == hostPeerID:
            do { try await send(.joinRequest(displayName: "Player", playerID: localPlayerID, protocolVersion: 1), campaign: UUID(), to: peer, using: transport) }
            catch { if self.transport === transport { errorMessage = error.localizedDescription } }
        case .disconnected(let peer) where peer == hostPeerID:
            hostPeerID = nil
            projection = nil
            errorMessage = "The host ended the co-op session."
        case .received(let peer, let data) where peer == hostPeerID:
            guard let envelope = try? CoopWireCodec.decode(data), envelope.protocolVersion == 1 else { return }
            switch envelope.payload {
            case .stateProjection(let update):
                apply(update)
            case .hostResponse(let response):
                apply(response.projection)
                if !response.accepted { errorMessage = response.reason }
            case .admissionNotice(let reason):
                projection = nil
                errorMessage = reason
            default:
                break
            }
        default:
            break
        }
    }

    private func apply(_ update: CoopStateProjection) {
        guard projection == nil || projection?.campaignID == update.campaignID,
              update.revision >= (projection?.revision ?? 0) else { return }
        projection = update
    }
}
