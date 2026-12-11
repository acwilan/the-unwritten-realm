import Foundation

public enum CoopStarterCampaign {
    public static let definitionID = "bell-beneath-the-inn"
    public static let title = "The Bell Beneath the Inn"
    public static let dedicatedCapacity = 2
    public static let hostPlayerID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    public static let hostCharacterID = UUID(uuidString: "00000000-0000-0000-0000-000000000101")!
    public static let companionCharacterID = UUID(uuidString: "00000000-0000-0000-0000-000000000102")!
    public static let openingEvent = openingEvent(language: .english)

    public static func openingEvent(language: AppLanguage) -> CommittedCoopEvent {
        CommittedCoopEvent(sequence: 0, payload: .narration(text: AppLocalization.string(
            "Rain ticks against the shutters while a bell sounds beneath the floorboards. The night is waiting for the party to decide what happens next.",
            language: language)))
    }

    public static func localizedTitle(in language: AppLanguage) -> String {
        AppLocalization.string(title, language: language)
    }

    public static func make(difficulty: CampaignDifficulty = .easy, dedicated: Bool = false, language: AppLanguage = .english) -> CoopCampaignState {
        func l(_ key: String) -> String { AppLocalization.string(key, language: language) }

        let scenes: [CoopSceneID: CoopScene] = [
            "inn": CoopScene(id: "inn", name: l("The Lantern & Lark"), description: l("Rain ticks against the shutters while a bell sounds beneath the floorboards."), exits: ["cellar"], landmarks: [l("the hearth"), l("the innkeeper's desk")]),
            "cellar": CoopScene(id: "cellar", name: l("The Cellar"), description: l("Barrels crowd a damp cellar. A sealed passage waits behind the oldest rack."), exits: ["inn", "passage"], landmarks: [l("the old rack"), l("a cracked bell")]),
            "passage": CoopScene(id: "passage", name: l("The Sealed Passage"), description: l("A narrow stone passage descends toward a shrine lit by blue fire."), exits: ["cellar", "shrine"], landmarks: [l("crescent carvings")]),
            "shrine": CoopScene(id: "shrine", name: l("The Underground Shrine"), description: l("A bell-shaped idol hangs over a circular chamber. Something moves beyond it."), exits: ["passage"], landmarks: [l("the bell idol")])
        ]
        let host = CoopPlayer(id: hostPlayerID, displayName: l("Host"), approved: true, characterID: hostCharacterID)
        let wayfarer = CoopCharacter(id: hostCharacterID, name: l("Wayfarer"), ownerID: dedicated ? nil : hostPlayerID, sceneID: "inn", zone: .nearby, hitPoints: 12, maxHitPoints: 12, defense: 11, might: 12, finesse: 11, insight: 12, presence: 10, inventory: ["rope", "healing_potion"])
        let companion = CoopCharacter(id: companionCharacterID, name: l("Lantern Scout"), sceneID: "inn", zone: .nearby, hitPoints: 9, maxHitPoints: 9, defense: 12, might: 10, finesse: 14, insight: 13, presence: 11)
        let hostActor = CoopActor(id: hostCharacterID, name: wayfarer.name, kind: .player, sceneID: "inn", zone: .nearby, hitPoints: wayfarer.hitPoints, maxHitPoints: wayfarer.maxHitPoints, defense: wayfarer.defense)
        let companionActor = CoopActor(id: companionCharacterID, name: companion.name, kind: .player, sceneID: "inn", zone: .nearby, hitPoints: companion.hitPoints, maxHitPoints: companion.maxHitPoints, defense: companion.defense)
        let bell = CoopActor(id: UUID(uuidString: "00000000-0000-0000-0000-000000000201")!, name: l("Bell Wraith"), kind: .hostile, sceneID: "shrine", zone: .engaged, hitPoints: 8, maxHitPoints: 8, defense: 12)
        let innkeeper = CoopActor(id: UUID(uuidString: "00000000-0000-0000-0000-000000000202")!, name: l("Innkeeper"), kind: .npc, sceneID: "inn", zone: .nearby, hitPoints: 10, maxHitPoints: 10, defense: 10)
        let actors = [hostActor, companionActor, bell, innkeeper]
        let world = CoopWorldState(currentSceneID: "inn", scenes: scenes, actors: Dictionary(uniqueKeysWithValues: actors.map { ($0.id, $0) }))
        return CoopCampaignState(difficulty: difficulty, language: language, party: CoopPartyState(players: dedicated ? [:] : [host.id: host], characters: [wayfarer.id: wayfarer, companion.id: companion], playerByCharacter: dedicated ? [:] : [wayfarer.id: host.id]), world: world, quests: ["bell": l("Discover why the bell beneath the inn has started ringing.")])
    }
}
