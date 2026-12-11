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
    private var remote: CoopRemoteSession?
    private var eventTask: Task<Void, Never>?
    private var peerNames: [CoopPeerID: String] = [:]

    public init(localPlayerID: CoopPlayerID? = nil) {
        let id = localPlayerID ?? (try? CoopInstallationIdentity().installationID) ?? UUID()
        installationID = id
        self.localPlayerID = id
    }

    public func host(difficulty: CampaignDifficulty = .easy, language: AppLanguage = .current) {
        stop()
        let campaign = CoopStarterCampaign.make(difficulty: difficulty, language: language)
        let opening = CoopStarterCampaign.openingEvent(language: language)
        localPlayerID = CoopStarterCampaign.hostPlayerID
        state = campaign
        isHost = true
        let ai = GameSession.defaultAI()
        let runtime = HostGameRuntime(state: campaign,
            interpreter: FallbackCoopInterpreter(primary: AIProviderCoopInterpreter(provider: ai), fallback: DeterministicCoopInterpreter()),
            narrator: AIProviderCoopNarrator(provider: ai), initialEvents: [opening])
        let service = CoopHostService(runtime: runtime, transport: makeTransport(), localPlayer: localPlayerID, capacity: 6)
        self.service = service
        projection = CoopStateProjection(state: campaign, playerID: localPlayerID, events: [opening])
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
        let remote = CoopRemoteSession(transport: makeTransport(), playerID: localPlayerID, displayName: "Player")
        self.remote = remote
        eventTask = Task { [weak self] in
            do {
                try await remote.browse()
                for await event in remote.events {
                    guard let self, self.remote === remote else { return }
                    switch event {
                    case .discoveryChanged:
                        self.peerNames = remote.peers
                        self.discoveredPeers = remote.peers.keys.sorted { remote.peers[$0, default: $0] < remote.peers[$1, default: $1] }
                    case .projection(let update): self.apply(update)
                    case .response(let response):
                        if !response.accepted { self.errorMessage = response.reason }
                    case .disconnected:
                        self.projection = nil
                        self.errorMessage = "The host ended the co-op session."
                    case .admissionNotice(let reason):
                        self.projection = nil
                        self.errorMessage = reason
                    case .failure(let message): self.errorMessage = message
                    case .awaitingAdmission: break
                    }
                }
            } catch {
                if self?.remote === remote { self?.errorMessage = error.localizedDescription }
            }
        }
    }

    public func displayName(for peer: CoopPeerID) -> String { peerNames[peer] ?? peer }

    public func invite(_ peer: CoopPeerID) {
        performRemote { try await $0.invite(peer) }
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
            performRemote { try await $0.submit(text) }
        }
    }

    public func claim(_ character: CoopCharacterID) {
        guard projection != nil else { return }
        if let service {
            Task {
                do { try await service.claimLocal(character) }
                catch { if self.service === service { errorMessage = error.localizedDescription } }
            }
        } else {
            performRemote { try await $0.claim(character) }
        }
    }

    public func stop() {
        eventTask?.cancel()
        eventTask = nil
        if let service { Task { try? await service.stop() } }
        if let remote { Task { await remote.stop() } }
        service = nil
        remote = nil
        state = nil
        projection = nil
        localPlayerID = installationID
        isHost = false
        isBrowsing = false
        isProcessing = false
        discoveredPeers = []
        peerNames = [:]
        pendingPlayers = [:]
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

    private func performRemote(_ operation: @escaping @MainActor (CoopRemoteSession) async throws -> Void) {
        guard let remote else { return }
        Task {
            do { try await operation(remote) }
            catch { if self.remote === remote { self.errorMessage = error.localizedDescription } }
        }
    }

    private func apply(_ update: CoopStateProjection) {
        guard projection == nil || projection?.campaignID == update.campaignID,
              update.revision >= (projection?.revision ?? 0) else { return }
        projection = update
    }
}
