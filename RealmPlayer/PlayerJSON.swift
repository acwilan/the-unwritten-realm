import Foundation

struct PlayerRequest: Decodable {
    let version: Int
    let type: String
    let requestID: UUID
    let payload: Payload

    struct Payload: Decodable {
        let characterID: UUID?
        let text: String?
    }

    static func decode(_ line: String) throws -> Self {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        // Foundation maps "id" to "Id" when decoding snake case.
        return try decoder.decode(Self.self, from: Data(line.utf8))
    }

    static func correlationID(_ line: String) -> UUID? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let id = object["request_id"] as? String else { return nil }
        return UUID(uuidString: id)
    }

    enum CodingKeys: String, CodingKey {
        case version, type, payload
        case requestID = "requestId"
    }
}

extension PlayerRequest.Payload {
    enum CodingKeys: String, CodingKey {
        case characterID = "characterId"
        case text
    }
}

private struct PlayerOutput<Payload: Encodable>: Encodable {
    let version = 1
    let type: String
    let requestID: UUID?
    let payload: Payload
}

enum PlayerJSON {
    static func encode(_ type: String, _ payload: some Encodable, request: UUID? = nil) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var bytes = try encoder.encode(PlayerOutput(type: type, requestID: request, payload: payload))
        bytes.append(10)
        return bytes
    }
}

struct PlayerCharacterView: Encodable {
    let id: UUID
    let name: String
    let ownerID: UUID?
    let sceneID: String
    let health: Int
    let maxHealth: Int
    let inventory: [String]

    init(_ character: CoopCharacter) {
        id = character.id
        name = character.name
        ownerID = character.ownerID
        sceneID = character.sceneID
        health = character.hitPoints
        maxHealth = character.maxHitPoints
        inventory = character.inventory
    }
}

struct PlayerProjectionView: Encodable {
    struct Path: Encodable {
        let id: String
        let name: String
    }

    struct Location: Encodable {
        let id: String
        let name: String
        let description: String
        let landmarks: [String]
        let paths: [Path]
    }

    struct Actor: Encodable {
        let id: UUID
        let name: String
        let kind: String
        let zone: String
        let health: Int
        let maxHealth: Int
    }

    let campaignLanguage: String?
    let campaignID: UUID
    let playerID: UUID
    let revision: UInt64
    let phase: String
    let characterID: UUID?
    let characters: [PlayerCharacterView]
    let location: Location?
    let facts: [String]
    let actors: [Actor]
    let activeActorID: UUID?
    let round: Int?
    let questObjectivesAvailable = false
    let campaignCompletionAvailable = false

    init(_ projection: CoopStateProjection, playerID: UUID) {
        campaignLanguage = projection.language?.rawValue
        campaignID = projection.campaignID
        self.playerID = playerID
        revision = projection.revision
        phase = projection.phase.rawValue
        characterID = projection.party.players[playerID]?.characterID
        characters = projection.party.characters.values.map(PlayerCharacterView.init).sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
        let scenes = projection.world.scenes
        location = scenes[projection.world.currentSceneID].map { scene in
            Location(id: scene.id, name: scene.name, description: scene.description, landmarks: scene.landmarks,
                     paths: scene.exits.compactMap { id in scenes[id].map { Path(id: id, name: $0.name) } })
        }
        facts = projection.world.facts.sorted()
        actors = projection.world.actors.values.map {
            Actor(id: $0.id, name: $0.name, kind: $0.kind.rawValue, zone: $0.zone.rawValue,
                  health: $0.hitPoints, maxHealth: $0.maxHitPoints)
        }.sorted { $0.id.uuidString < $1.id.uuidString }
        activeActorID = projection.encounter?.activeActorID
        round = projection.encounter?.round
    }
}

struct PlayerStory: Encodable {
    let eventID: UUID
    let sequence: UInt64
    let turnID: UUID?
    let text: String?
    let expression: String?
    let dice: [Int]?
    let modifier: Int?
    let total: Int?
    let reason: String?

    init?(_ event: CommittedCoopEvent) {
        eventID = event.id
        sequence = event.sequence
        turnID = event.causedBy
        switch event.payload {
        case .narration(let text), .privateObservation(let text, _):
            self.text = text
            (expression, dice, modifier, total, reason) = (nil, nil, nil, nil, nil)
        case .rollResolved(let expression, let dice, let modifier, let total, let reason):
            text = nil
            (self.expression, self.dice, self.modifier, self.total, self.reason) = (expression, dice, modifier, total, reason)
        default:
            return nil
        }
    }
}

struct PlayerTurn: Encodable {
    let turnID: UUID
    let firstSequence: UInt64
    let lastSequence: UInt64
    let revision: UInt64
    let duplicate: Bool
}

struct PlayerSelection: Encodable {
    let characterID: UUID
    let sequence: UInt64
}
