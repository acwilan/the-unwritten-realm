import Foundation

public struct CoopHostResponse: Codable, Equatable, Sendable {
    public let accepted: Bool
    public let reason: String?
    public let events: [CommittedCoopEvent]
    public let projection: CoopStateProjection
    public let duplicate: Bool
    public init(accepted: Bool, reason: String? = nil, events: [CommittedCoopEvent] = [], projection: CoopStateProjection, duplicate: Bool = false) {
        self.accepted = accepted; self.reason = reason; self.events = events; self.projection = projection; self.duplicate = duplicate
    }
}

public struct CoopStateProjection: Codable, Equatable, Sendable {
    public let campaignID: CoopCampaignID
    public let language: AppLanguage?
    public let difficulty: CampaignDifficulty
    public let revision: UInt64
    public let phase: CoopPlayPhase
    public let party: CoopPartyState
    public let world: CoopWorldState
    public let encounter: CoopEncounterState?
    public let visibleEvents: [CommittedCoopEvent]

    public init(state: CoopCampaignState, playerID: CoopPlayerID?, events: [CommittedCoopEvent] = []) {
        campaignID = state.campaignID
        language = state.language
        difficulty = state.difficulty
        revision = state.revision
        phase = state.phase
        let character = playerID.flatMap { state.party.players[$0]?.characterID }.flatMap { state.party.characters[$0] }
        let scene = character?.sceneID ?? state.world.currentSceneID
        encounter = scene == state.world.currentSceneID ? state.encounter : nil
        let visibleCharacters = state.party.characters.filter { _, character in
            playerID == nil || character.ownerID == nil || character.ownerID == playerID || character.sceneID == scene
        }.mapValues { character in
            var visible = character
            if playerID != nil, character.ownerID != playerID { visible.inventory = [] }
            return visible
        }
        let players = state.party.players.mapValues { player in
            var visible = player
            if playerID != nil { visible.peerID = nil }
            return visible
        }
        party = CoopPartyState(players: players, characters: visibleCharacters,
                               playerByCharacter: state.party.playerByCharacter.filter { visibleCharacters[$0.key] != nil })
        let visibleActors = state.world.actors.filter { _, actor in
            actor.sceneID == scene || visibleCharacters[actor.id] != nil
        }
        world = CoopWorldState(currentSceneID: scene, scenes: state.world.scenes, actors: visibleActors, facts: state.world.facts)
        visibleEvents = events.filter {
            guard $0.audience.includes(playerID) else { return false }
            if playerID != nil {
                switch $0.payload {
                case .playerRegistered, .playerApproved: return false
                default: break
                }
            }
            return true
        }
    }
}

public struct CoopRuntimeError: Error, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

extension CoopRuntimeError: LocalizedError {
    public var errorDescription: String? { message }
}
