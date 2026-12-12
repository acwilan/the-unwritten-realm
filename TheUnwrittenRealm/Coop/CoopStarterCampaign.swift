import Foundation

struct CoopCampaignDefinition: Decodable, Sendable {
    struct Scene: Decodable, Sendable {
        let id: String
        let name: String
        let description: String
        let exits: [String]?
        let landmarks: [String]?
    }

    struct Character: Decodable, Sendable {
        let id: UUID
        let name: String
        let sceneID: String
        let zone: RelativeZone
        let hitPoints: Int
        let maxHitPoints: Int
        let defense: Int
        let might: Int
        let finesse: Int
        let insight: Int
        let presence: Int
        let inventory: [String]?
    }

    struct Actor: Decodable, Sendable {
        let id: UUID
        let name: String
        let sceneID: String
        let zone: RelativeZone
        let hitPoints: Int
        let maxHitPoints: Int
        let defense: Int
        let kind: CoopActorKind
    }

    let schemaVersion: Int
    let id: String
    let title: String
    let openingNarration: String
    let startingSceneID: String
    let scenes: [Scene]
    let characters: [Character]
    let actors: [Actor]?
    let quests: [String: String]?

    static func isValidID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        return (1...64).contains(bytes.count) && bytes.first != 45 && bytes.last != 45 &&
            bytes.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }

    static func read(_ url: URL, data: Data? = nil) throws -> Self {
        do {
            let definition = try JSONDecoder().decode(Self.self, from: data ?? Data(contentsOf: url))
            try definition.validate()
            return definition
        } catch {
            // DecodingError's description includes the coding path and enum/type mismatch.
            let detail = error is DecodingError ? String(describing: error) : error.localizedDescription
            throw CoopRuntimeError("\(url.path): \(detail)")
        }
    }

    private func validate() throws {
        func require(_ condition: Bool, _ message: String) throws {
            guard condition else { throw CoopRuntimeError(message) }
        }
        func hasText(_ value: String) -> Bool {
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        func validateEntity(name: String, sceneID: String, hitPoints: Int, maxHitPoints: Int,
                            defense: Int, field: String, sceneIDs: Set<String>) throws {
            try require(hasText(name), "\(field).name must have text.")
            try require(sceneIDs.contains(sceneID), "\(field).sceneID references unknown scene '\(sceneID)'.")
            try require((1...999).contains(maxHitPoints), "\(field).maxHitPoints must be in 1...999.")
            try require(hitPoints > 0 && hitPoints <= maxHitPoints, "\(field).hitPoints must be in 1...maxHitPoints.")
            try require((1...999).contains(defense), "\(field).defense must be in 1...999.")
        }

        try require(schemaVersion == 1, "Unsupported schemaVersion \(schemaVersion). Expected 1.")
        try require(Self.isValidID(id), "id must be a lowercase ASCII slug of up to 64 characters.")
        try require(hasText(title) && !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                    "title must have text and contain no control characters.")
        try require(hasText(openingNarration), "openingNarration must have text.")
        let sceneIDs = Set(scenes.map(\.id))
        try require(sceneIDs.count == scenes.count, "scenes must have unique IDs.")
        try require(sceneIDs.contains(startingSceneID), "startingSceneID references unknown scene '\(startingSceneID)'.")
        for (index, scene) in scenes.enumerated() {
            let field = "scenes[\(index)]"
            try require(hasText(scene.id), "\(field).id must have text.")
            try require(hasText(scene.name), "\(field).name must have text.")
            try require(hasText(scene.description), "\(field).description must have text.")
            for exit in scene.exits ?? [] {
                try require(sceneIDs.contains(exit), "\(field).exits references unknown scene '\(exit)'.")
            }
            try require((scene.landmarks ?? []).allSatisfy(hasText), "\(field).landmarks must have text.")
        }
        try require(!characters.isEmpty, "characters must contain at least one playable character.")
        var entityIDs = Set<UUID>()
        for (index, character) in characters.enumerated() {
            let field = "characters[\(index)]"
            try require(entityIDs.insert(character.id).inserted, "\(field).id duplicates entity \(character.id).")
            try validateEntity(name: character.name, sceneID: character.sceneID, hitPoints: character.hitPoints,
                               maxHitPoints: character.maxHitPoints, defense: character.defense, field: field, sceneIDs: sceneIDs)
            for (name, score) in [("might", character.might), ("finesse", character.finesse),
                                  ("insight", character.insight), ("presence", character.presence)] {
                try require((1...999).contains(score), "\(field).\(name) must be in 1...999.")
            }
            try require((character.inventory ?? []).allSatisfy(hasText), "\(field).inventory must have text.")
        }
        for (index, actor) in (actors ?? []).enumerated() {
            let field = "actors[\(index)]"
            try require(entityIDs.insert(actor.id).inserted, "\(field).id duplicates entity \(actor.id).")
            try require(actor.kind != .player, "\(field).kind must be npc or hostile.")
            try validateEntity(name: actor.name, sceneID: actor.sceneID, hitPoints: actor.hitPoints,
                               maxHitPoints: actor.maxHitPoints, defense: actor.defense, field: field, sceneIDs: sceneIDs)
        }
        for (key, value) in quests ?? [:] {
            try require(hasText(key) && hasText(value), "quests['\(key)'] must have a nonblank ID and text.")
        }
    }

    func title(in language: AppLanguage) -> String { text(title, in: language) }

    private func text(_ value: String, in language: AppLanguage) -> String {
        id == CoopStarterCampaign.definitionID ? AppLocalization.string(value, language: language) : value
    }

    func openingEvent(in language: AppLanguage) -> CommittedCoopEvent {
        CommittedCoopEvent(sequence: 0, payload: .narration(text: text(openingNarration, in: language)))
    }

    func make(difficulty: CampaignDifficulty, language: AppLanguage, localPlayer: CoopPlayer? = nil) -> CoopCampaignState {
        func localized(_ value: String) -> String { text(value, in: language) }

        let scenes = scenes.map {
            CoopScene(id: $0.id, name: localized($0.name), description: localized($0.description),
                      exits: $0.exits ?? [], landmarks: ($0.landmarks ?? []).map(localized))
        }
        let characters = characters.map {
            CoopCharacter(id: $0.id, name: localized($0.name),
                          ownerID: localPlayer?.characterID == $0.id ? localPlayer?.id : nil,
                          sceneID: $0.sceneID, zone: $0.zone, hitPoints: $0.hitPoints, maxHitPoints: $0.maxHitPoints,
                          defense: $0.defense, might: $0.might, finesse: $0.finesse, insight: $0.insight,
                          presence: $0.presence, inventory: $0.inventory ?? [])
        }
        let playerActors = characters.map {
            CoopActor(id: $0.id, name: $0.name, kind: .player, sceneID: $0.sceneID, zone: $0.zone,
                      hitPoints: $0.hitPoints, maxHitPoints: $0.maxHitPoints, defense: $0.defense)
        }
        let otherActors = (actors ?? []).map {
            CoopActor(id: $0.id, name: localized($0.name), kind: $0.kind, sceneID: $0.sceneID, zone: $0.zone,
                      hitPoints: $0.hitPoints, maxHitPoints: $0.maxHitPoints, defense: $0.defense)
        }
        let world = CoopWorldState(currentSceneID: startingSceneID,
                                   scenes: Dictionary(uniqueKeysWithValues: scenes.map { ($0.id, $0) }),
                                   actors: Dictionary(uniqueKeysWithValues: (playerActors + otherActors).map { ($0.id, $0) }))
        var party = CoopPartyState(characters: Dictionary(uniqueKeysWithValues: characters.map { ($0.id, $0) }))
        if let localPlayer, let characterID = localPlayer.characterID {
            party.players[localPlayer.id] = localPlayer
            party.playerByCharacter[characterID] = localPlayer.id
        }
        return CoopCampaignState(difficulty: difficulty, language: language, party: party, world: world,
                                 quests: (quests ?? [:]).mapValues(localized))
    }
}

private final class CampaignResourceAnchor {}

public enum CoopStarterCampaign {
    public static let definitionID = "bell-beneath-the-inn"
    public static var title: String { requiredDefinition.title }
    public static var dedicatedCapacity: Int { requiredDefinition.characters.count }
    public static let hostPlayerID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    public static let hostCharacterID = UUID(uuidString: "00000000-0000-0000-0000-000000000101")!
    public static let companionCharacterID = UUID(uuidString: "00000000-0000-0000-0000-000000000102")!
    public static let openingEvent = openingEvent(language: .english)

    static let bundledDefinition: Result<CoopCampaignDefinition, any Error> = Result {
        let bundled = Bundle(for: CampaignResourceAnchor.self).url(forResource: definitionID, withExtension: "json")
        #if os(macOS)
        let adjacent = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent()
            .appending(path: "realm-host-localization/\(definitionID).json")
        let resource = bundled ?? adjacent
        #else
        let resource = bundled ?? Bundle.main.url(forResource: definitionID, withExtension: "json")
        #endif
        guard let resource else { throw CoopRuntimeError("Bundled campaign \(definitionID).json is missing.") }
        let definition = try CoopCampaignDefinition.read(resource)
        guard definition.id == definitionID, definition.characters.contains(where: { $0.id == hostCharacterID }) else {
            throw CoopRuntimeError("Invalid bundled campaign at \(resource.path).")
        }
        return definition
    }

    private static var requiredDefinition: CoopCampaignDefinition {
        do { return try bundledDefinition.get() }
        catch { preconditionFailure(error.localizedDescription) }
    }

    public static func openingEvent(language: AppLanguage) -> CommittedCoopEvent {
        requiredDefinition.openingEvent(in: language)
    }

    public static func localizedTitle(in language: AppLanguage) -> String {
        requiredDefinition.title(in: language)
    }

    public static func make(difficulty: CampaignDifficulty = .easy, dedicated: Bool = false, language: AppLanguage = .english) -> CoopCampaignState {
        let host = CoopPlayer(id: hostPlayerID, displayName: AppLocalization.string("Host", language: language),
                              approved: true, characterID: hostCharacterID)
        return requiredDefinition.make(difficulty: difficulty, language: language, localPlayer: dedicated ? nil : host)
    }
}
