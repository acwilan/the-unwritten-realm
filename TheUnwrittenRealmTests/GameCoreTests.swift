import XCTest
@testable import TheUnwrittenRealm

final class GameCoreTests: XCTestCase {
    func testAIResponseParsingAcceptsFencedInterpreterJSON() {
        let content = "```json\n{\"intent\":\"explore\",\"referencedItemName\":null,\"destinationID\":null,\"approach\":\"Look around\",\"desiredOutcome\":\"Observe the room\",\"targetID\":null,\"targetName\":null}\n```"

        XCTAssertEqual(AIResponseParsing.action(from: content)?.intent, .explore)
    }

    func testAIResponseParsingRejectsStructuredInterpreterOutputAsNarration() {
        let content = "```json\n{\"intent\":\"explore\",\"referencedItemName\":null,\"destinationID\":null,\"approach\":\"Look around\",\"desiredOutcome\":\"Observe the room\",\"targetID\":null,\"targetName\":null}\n```"

        XCTAssertNil(AIResponseParsing.narrationText(from: content))
    }

    func testAIResponseParsingUnwrapsStructuredNarration() {
        XCTAssertEqual(AIResponseParsing.narrationText(from: "{\"narration\":\"The rain fades.\"}"), "The rain fades.")
    }

    func testSupportedLanguagesUseEnglishAsTheDefaultAndStableLocaleCodes() {
        XCTAssertEqual(AppLanguage.english.rawValue, "en")
        XCTAssertEqual(AppLanguage.allCases, [.english, .spanish, .portuguese, .french, .german, .italian])
        XCTAssertEqual(AppLanguage.english.locale.identifier, "en")
    }

    func testBundledCoopCampaignPreservesLocalizedContentAndHostOwnership() throws {
        let narrationKey = "Rain ticks against the shutters while a bell sounds beneath the floorboards. The night is waiting for the party to decide what happens next."
        let sceneNames = ["inn": "The Lantern & Lark", "cellar": "The Cellar",
                          "passage": "The Sealed Passage", "shrine": "The Underground Shrine"]
        let exits = ["inn": ["cellar"], "cellar": ["inn", "passage"],
                     "passage": ["cellar", "shrine"], "shrine": ["passage"]]
        let actorNames = ["Wayfarer", "Lantern Scout", "Bell Wraith", "Innkeeper"]
        let questKey = "Discover why the bell beneath the inn has started ringing."
        let host = CoopStarterCampaign.hostPlayerID
        let wayfarer = CoopStarterCampaign.hostCharacterID
        let scout = CoopStarterCampaign.companionCharacterID

        for language in AppLanguage.allCases {
            func localized(_ key: String) -> String { AppLocalization.string(key, language: language) }
            let campaign = CoopStarterCampaign.make(language: language)
            XCTAssertEqual(campaign.language, language)
            XCTAssertEqual(CoopStarterCampaign.localizedTitle(in: language), localized("The Bell Beneath the Inn"))
            XCTAssertEqual(CoopStarterCampaign.openingEvent(language: language).payload, .narration(text: localized(narrationKey)))
            XCTAssertEqual(campaign.world.currentSceneID, "inn")
            XCTAssertEqual(campaign.world.scenes.mapValues(\.name), sceneNames.mapValues(localized))
            XCTAssertEqual(campaign.world.scenes.mapValues(\.exits), exits)
            XCTAssertEqual(Set(campaign.world.actors.values.map(\.name)), Set(actorNames.map(localized)))
            XCTAssertEqual(campaign.quests, ["bell": localized(questKey)])
            XCTAssertEqual(campaign.party.playerByCharacter, [wayfarer: host])
            XCTAssertEqual(campaign.party.players[host]?.displayName, localized("Host"))
            XCTAssertEqual(campaign.party.characters[wayfarer]?.ownerID, host)
            XCTAssertEqual(campaign.party.characters[wayfarer]?.inventory, ["rope", "healing_potion"])
            XCTAssertEqual(campaign.party.characters[scout]?.finesse, 14)
            XCTAssertNil(campaign.party.characters[scout]?.ownerID)
        }
    }

    func testStarterCampaignUsesCustomCharacterProfile() {
        let profile = CharacterCreationProfile(name: "Juniper", type: .shadow, abilities: ["Quiet Step", "Keen Eye"])
        let campaign = StarterCampaign.make(profile: profile)

        XCTAssertEqual(campaign.player.name, "Juniper")
        XCTAssertEqual(campaign.player.characterType, .shadow)
        XCTAssertEqual(campaign.player.abilities, ["Quiet Step", "Keen Eye"])
        XCTAssertEqual(campaign.player.attributes[.finesse], 15)
        XCTAssertEqual(campaign.player.maxHitPoints, 10)
    }

    func testSpanishCampaignLocalizesContentAndRecognizesSpanishInvestigation() async throws {
        let campaign = StarterCampaign.make(language: .spanish)
        XCTAssertEqual(campaign.language, .spanish)
        XCTAssertEqual(campaign.title, "La luna bajo la colina")
        XCTAssertEqual(campaign.quests["moon_vault"]?.title, campaign.title)
        XCTAssertEqual(campaign.currentLocation?.name, "La Linterna y la Alondra")

        let context = ContextBuilder().build(for: campaign)
        let action = try await FakeAIProvider().interpret(
            command: PlayerCommand(rawText: "Miro alrededor buscando salidas"), context: context
        )
        XCTAssertEqual(action.intent, .investigate)

        var state = campaign
        var engine = GameTurnEngine(ai: FakeAIProvider(), random: SequenceRandomSource([20]))
        let result = await engine.process(PlayerCommand(rawText: "Miro alrededor buscando salidas"), state: &state) { _ in }
        XCTAssertNotNil(result.check)
        XCTAssertFalse(result.narration.isEmpty)
    }

    func testSkillCheckUsesInjectedRoll() {
        var state = StarterCampaign.make()
        var engine = RulesEngine()
        let action = InterpretedAction(intent: .investigate, approach: "inspect the map", desiredOutcome: "learn something")
        var random: any RandomSource = SequenceRandomSource([20])
        let result = engine.resolve(action, in: state, random: &random)
        XCTAssertEqual(result.check?.roll, 20)
        XCTAssertEqual(result.check?.outcome, .criticalSuccess)
        XCTAssertTrue(result.events.contains(where: { $0.kind == GameEventKind.skillCheckResolved }))
    }

    func testCampaignDifficultyAdjustsSinglePlayerTarget() {
        let action = InterpretedAction(intent: .investigate, approach: "inspect the map", desiredOutcome: "learn something")

        var easyState = StarterCampaign.make(difficulty: .easy)
        var easyEngine = RulesEngine()
        var easyRandom: any RandomSource = SequenceRandomSource([9])
        let easyResult = easyEngine.resolve(action, in: easyState, random: &easyRandom)

        var difficultState = StarterCampaign.make(difficulty: .difficult)
        var difficultEngine = RulesEngine()
        var difficultRandom: any RandomSource = SequenceRandomSource([9])
        let difficultResult = difficultEngine.resolve(action, in: difficultState, random: &difficultRandom)

        XCTAssertEqual(easyResult.check?.difficulty, 10)
        XCTAssertEqual(easyResult.check?.outcome, .success)
        XCTAssertEqual(difficultResult.check?.difficulty, 14)
        XCTAssertEqual(difficultResult.check?.outcome, .failure)
    }

    func testMissingItemCannotMutateInventory() {
        let state = StarterCampaign.make()
        var engine = RulesEngine()
        let action = InterpretedAction(intent: .useItem, approach: "drink it", desiredOutcome: "become invisible", referencedItemName: "invisibility potion")
        var random: any RandomSource = SequenceRandomSource([1])
        let result = engine.resolve(action, in: state, random: &random)
        XCTAssertFalse(result.isValid)
        XCTAssertTrue(result.events.isEmpty)
    }

    func testTravelAppliesOnlyToConnectedLocation() {
        var state = StarterCampaign.make()
        var engine = RulesEngine()
        let action = InterpretedAction(intent: .travel, approach: "go to the chapel", desiredOutcome: "arrive", destinationID: "chapel")
        var random: any RandomSource = SequenceRandomSource([10])
        let result = engine.resolve(action, in: state, random: &random)
        XCTAssertFalse(result.isValid)
        XCTAssertEqual(state.currentLocationID, "tavern")
    }

    func testApplyEventsMutatesCanonicalState() {
        var state = StarterCampaign.make()
        state.apply(GameEvent(kind: .locationChanged, targetID: "square", text: "Village Square"))
        state.apply(GameEvent(kind: .npcDispositionChanged, targetID: "elian", value: 12))
        state.apply(GameEvent(kind: .factDiscovered, text: "A hidden bell marks the safe path."))
        XCTAssertEqual(state.currentLocationID, "square")
        XCTAssertEqual(state.npcs["elian"]?.disposition, 12)
        XCTAssertTrue(state.discoveredFacts.contains("A hidden bell marks the safe path."))
    }

    func testSuccessfulInvestigationDiscoversLocationClue() {
        var state = StarterCampaign.make()
        var engine = RulesEngine()
        let action = InterpretedAction(intent: .investigate, approach: "inspect the map", desiredOutcome: "find a hidden route")
        var random: any RandomSource = SequenceRandomSource([20])

        let result = engine.resolve(action, in: state, random: &random)

        XCTAssertTrue(result.events.contains(where: { $0.kind == .factDiscovered }))
        XCTAssertTrue(result.explanation.contains("Mira's map"))
        result.events.forEach { state.apply($0) }
        XCTAssertTrue(state.discoveredFacts.contains("Mira's map marks the Old Road as a route toward the Sunken Vault."))
    }

    func testSuccessfulQuestionRevealsNPCFact() {
        var state = StarterCampaign.make()
        var engine = RulesEngine()
        let action = InterpretedAction(intent: .persuade, targetID: "mira", approach: "ask Mira about the vault", desiredOutcome: "learn what she knows")
        var random: any RandomSource = SequenceRandomSource([20])

        let result = engine.resolve(action, in: state, random: &random)

        XCTAssertTrue(result.events.contains(where: { $0.kind == .npcDispositionChanged }))
        XCTAssertTrue(result.events.contains(where: { $0.kind == .factDiscovered && $0.text == "The duke's seal opens the vault." }))
        XCTAssertTrue(result.explanation.contains("The duke's seal opens the vault."))
    }

    func testContextDoesNotLeakNPCSecrets() {
        let state = StarterCampaign.make()
        let context = ContextBuilder().build(for: state)
        let mira = try! XCTUnwrap(context.nearbyNPCs.first(where: { $0.id == "mira" }))
        XCTAssertTrue(mira.knownFacts.contains("The duke's seal opens the vault."))
        XCTAssertFalse(mira.knownFacts.contains("She once worked for the duke's spies."))
    }

    func testLegacySaveWithoutLanguagePreservesProgressAndDefaultsToEnglish() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = JSONCampaignStore(url: directory.appendingPathComponent("campaign.json"))

        let campaignID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let eventID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        let turnID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000003"))
        var original = StarterCampaign.make(difficulty: .difficult, language: .english)
        original.schemaVersion = 2
        original.campaignID = campaignID
        original.title = "A saved adventure"
        original.currentLocationID = "chapel"
        original.player.hitPoints -= 2
        original.discoveredFacts = ["The altar has a hidden mechanism."]
        original.turnNumber = 4
        original.apply(GameEvent(id: eventID, kind: .timeAdvanced, value: 15))
        original.recentTurns = [
            ConversationEntry(id: turnID, speaker: .player, text: "Inspect the altar.",
                              eventSummaries: ["Time passed."], date: Date(timeIntervalSince1970: 0))
        ]

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try encoder.encode(original)
        var legacySave = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacySave.removeValue(forKey: "language")
        try JSONSerialization.data(withJSONObject: legacySave).write(to: store.url)

        var expected = original
        expected.schemaVersion = CampaignState.currentSchemaVersion
        let migrated = try XCTUnwrap(store.load())
        XCTAssertEqual(migrated.language, .english)
        XCTAssertEqual(migrated, expected)

        try store.save(migrated)
        XCTAssertEqual(try store.load(), expected)
    }

    func testSpanishSaveRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = JSONCampaignStore(url: directory.appendingPathComponent("campaign.json"))
        var original = StarterCampaign.make(language: .spanish)
        original.recentTurns[0] = ConversationEntry(
            id: original.recentTurns[0].id,
            speaker: original.recentTurns[0].speaker,
            speakerName: original.recentTurns[0].speakerName,
            text: original.recentTurns[0].text,
            eventSummaries: original.recentTurns[0].eventSummaries,
            date: Date(timeIntervalSinceReferenceDate: 123456.789123)
        )
        try store.save(original)
        let reloaded = try XCTUnwrap(store.load())
        XCTAssertEqual(reloaded.language, .spanish)
        XCTAssertEqual(reloaded, original)
        try store.delete()
    }

    func testNarrationFailurePreservesResolvedEvents() async {
        struct FailingNarrator: AIProvider {
            func interpret(command: PlayerCommand, context: DMContext) async throws -> InterpretedAction { InterpretedAction(intent: .investigate, approach: command.rawText, desiredOutcome: "learn") }
            func narrate(context: NarrationContext) async throws -> String { throw AIProviderError.unavailable }
            func extractMemories(context: NarrationContext) async throws -> [MemoryCandidate] { [] }
        }
        var state = StarterCampaign.make()
        var engine = GameTurnEngine(ai: FailingNarrator(), random: SequenceRandomSource([20]))
        let result = await engine.process(PlayerCommand(rawText: "inspect the altar"), state: &state) { _ in }
        XCTAssertFalse(result.events.isEmpty)
        XCTAssertEqual(state.turnNumber, 1)
        XCTAssertTrue(state.recentTurns.last?.text.contains("world") == true)
    }

    func testProviderFallsBackWhenPrimaryIsUnavailable() async throws {
        struct UnavailableProvider: AIProvider {
            func interpret(command: PlayerCommand, context: DMContext) async throws -> InterpretedAction { throw AIProviderError.unavailable }
            func narrate(context: NarrationContext) async throws -> String { throw AIProviderError.unavailable }
            func extractMemories(context: NarrationContext) async throws -> [MemoryCandidate] { throw AIProviderError.unavailable }
        }
        let campaign = StarterCampaign.make()
        let context = ContextBuilder().build(for: campaign)
        let provider = FallbackAIProvider(primary: UnavailableProvider(), fallback: FakeAIProvider())
        let action = try await provider.interpret(command: PlayerCommand(rawText: "look around"), context: context)
        XCTAssertEqual(action.intent, .investigate)
    }

    func testFakeProviderRecognizesQuestionForNearbyNPC() async throws {
        let campaign = StarterCampaign.make()
        let context = ContextBuilder().build(for: campaign)
        let action = try await FakeAIProvider().interpret(
            command: PlayerCommand(rawText: "Ask Mira what she knows about the vault."),
            context: context
        )
        XCTAssertEqual(action.intent, .persuade)
        XCTAssertEqual(action.targetID, "mira")
    }

    func testFakeProviderDoesNotTurnUnsupportedInputIntoExploration() async throws {
        let campaign = StarterCampaign.make()
        let context = ContextBuilder().build(for: campaign)
        let action = try await FakeAIProvider().interpret(
            command: PlayerCommand(rawText: "I pull down my pants and pee in the floor"),
            context: context
        )

        XCTAssertEqual(action.intent, .unknown)
    }

    func testUnknownActionDoesNotRollOrChangeTheWorld() {
        var state = StarterCampaign.make()
        var engine = RulesEngine()
        let action = InterpretedAction(intent: .unknown, approach: "do something unsupported", desiredOutcome: "anything")
        var random: any RandomSource = SequenceRandomSource([20])

        let result = engine.resolve(action, in: state, random: &random)

        XCTAssertFalse(result.isValid)
        XCTAssertNil(result.check)
        XCTAssertTrue(result.events.isEmpty)
        XCTAssertFalse(result.explanation.isEmpty)
    }

    func testCoopHostAuthoritativelyRejectsStaleAndDuplicateCommands() async throws {
        let initial = CoopStarterCampaign.make()
        let runtime = HostGameRuntime(state: initial, dice: ScriptedCoopDice([20]))
        let accepted = await runtime.receive(CoopPlayerIntentSubmission(campaignID: initial.campaignID, playerID: CoopStarterCampaign.hostPlayerID, baseRevision: 0, text: "inspect the bell"))
        XCTAssertTrue(accepted.accepted)
        XCTAssertFalse(accepted.events.isEmpty)

        let duplicateID = UUID()
        let nextRevision = accepted.projection.revision
        let first = await runtime.receive(CoopPlayerIntentSubmission(commandID: duplicateID, campaignID: initial.campaignID, playerID: CoopStarterCampaign.hostPlayerID, baseRevision: nextRevision, text: "inspect the bell"))
        let duplicate = await runtime.receive(CoopPlayerIntentSubmission(commandID: duplicateID, campaignID: initial.campaignID, playerID: CoopStarterCampaign.hostPlayerID, baseRevision: nextRevision, text: "inspect the bell"))
        XCTAssertTrue(first.accepted)
        XCTAssertTrue(duplicate.duplicate)
        XCTAssertEqual(first.events, duplicate.events)

        let stale = await runtime.receive(CoopPlayerIntentSubmission(campaignID: initial.campaignID, playerID: CoopStarterCampaign.hostPlayerID, baseRevision: 0, text: "inspect again"))
        XCTAssertFalse(stale.accepted)
        XCTAssertTrue(stale.reason?.contains("out of date") == true)
    }

    func testCampaignDifficultyAdjustsCoopTarget() async {
        let easy = CoopStarterCampaign.make(difficulty: .easy)
        let difficult = CoopStarterCampaign.make(difficulty: .difficult)
        let easyRuntime = HostGameRuntime(state: easy, dice: ScriptedCoopDice([9]))
        let difficultRuntime = HostGameRuntime(state: difficult, dice: ScriptedCoopDice([9]))

        _ = await easyRuntime.receive(CoopPlayerIntentSubmission(campaignID: easy.campaignID, playerID: CoopStarterCampaign.hostPlayerID, baseRevision: 0, text: "inspect the bell"))
        _ = await difficultRuntime.receive(CoopPlayerIntentSubmission(campaignID: difficult.campaignID, playerID: CoopStarterCampaign.hostPlayerID, baseRevision: 0, text: "inspect the bell"))

        let easySnapshot = await easyRuntime.snapshot()
        let difficultSnapshot = await difficultRuntime.snapshot()
        XCTAssertTrue(easySnapshot.world.facts.contains("A successful insight check revealed progress."))
        XCTAssertFalse(difficultSnapshot.world.facts.contains("A successful insight check revealed progress."))
    }

    func testCoopHostLocalizesSharedStoryAndPreservesLegacyProjectionDecoding() async throws {
        let hosted = try CoopHostCampaign.create(language: .spanish, dedicated: false)
        XCTAssertEqual(hosted.state.world.scenes["inn"]?.name, "La Linterna y la Alondra")
        XCTAssertEqual(hosted.state.world.scenes["cellar"]?.name, "El sótano")
        XCTAssertEqual(hosted.state.quests["bell"], "Descubre por qué ha empezado a sonar la campana bajo la posada.")
        guard case .narration(let opening) = hosted.events.first?.payload else {
            return XCTFail("The campaign should open with narration.")
        }
        XCTAssertTrue(opening.hasPrefix("La lluvia repiquetea"))

        let runtime = HostGameRuntime(state: hosted.state, dice: ScriptedCoopDice([20]), initialEvents: hosted.events)
        let result = await runtime.receive(CoopPlayerIntentSubmission(campaignID: hosted.state.campaignID,
            playerID: CoopStarterCampaign.hostPlayerID, baseRevision: hosted.state.revision, text: "Inspecciono el suelo"))
        XCTAssertTrue(result.accepted)
        XCTAssertEqual(result.projection.language, .spanish)
        XCTAssertTrue(result.events.contains {
            if case .narration(let text) = $0.payload {
                return text.contains("prueba de perspicacia") && text.contains("La Linterna y la Alondra")
            }
            return false
        })

        let travel = await runtime.receive(CoopPlayerIntentSubmission(campaignID: hosted.state.campaignID,
            playerID: CoopStarterCampaign.hostPlayerID, baseRevision: result.projection.revision, text: "Voy a El sótano"))
        XCTAssertTrue(travel.accepted)
        XCTAssertEqual(travel.projection.world.currentSceneID, "cellar")
        XCTAssertTrue(travel.events.contains {
            if case .narration(let text) = $0.payload { return text.contains("El sótano") }
            return false
        })

        let bytes = try JSONEncoder().encode(result.projection)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        legacy.removeValue(forKey: "language")
        let oldProjection = try JSONDecoder().decode(CoopStateProjection.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(oldProjection.language)
        XCTAssertEqual(oldProjection.visibleEvents, result.projection.visibleEvents)
    }

    func testCoopProjectionIncludesOpeningNarration() async {
        let initial = CoopStarterCampaign.make()
        let runtime = HostGameRuntime(state: initial, initialEvents: [CoopStarterCampaign.openingEvent])

        let projection = await runtime.projection(for: CoopStarterCampaign.hostPlayerID)

        XCTAssertTrue(projection.visibleEvents.contains { event in
            if case .narration(let text) = event.payload {
                return text == "Rain ticks against the shutters while a bell sounds beneath the floorboards. The night is waiting for the party to decide what happens next."
            }
            return false
        })
    }

    func testCoopProjectionFiltersPrivateAudienceAtSerializationBoundary() throws {
        let initial = CoopStarterCampaign.make()
        let otherPlayer = UUID()
        let privateEvent = CommittedCoopEvent(sequence: 1, audience: .players([CoopStarterCampaign.hostPlayerID]), payload: .privateObservation(text: "Only the host can see this clue.", playerID: CoopStarterCampaign.hostPlayerID))
        let hostProjection = CoopStateProjection(state: initial, playerID: CoopStarterCampaign.hostPlayerID, events: [privateEvent])
        let otherProjection = CoopStateProjection(state: initial, playerID: otherPlayer, events: [privateEvent])
        XCTAssertEqual(hostProjection.visibleEvents.count, 1)
        XCTAssertTrue(otherProjection.visibleEvents.isEmpty)
        let encoded = try JSONEncoder().encode(otherProjection)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("Only the host can see this clue."))
    }

    func testCoopJournalReplaysCommittedEvents() throws {
        let initial = CoopStarterCampaign.make()
        let event = CommittedCoopEvent(sequence: 1, payload: .worldFactDiscovered(fact: "The bell is bound to the shrine."))
        let replayed = try CoopReplay.apply([event], to: initial)
        XCTAssertEqual(replayed.revision, 1)
        XCTAssertTrue(replayed.world.facts.contains("The bell is bound to the shrine."))
    }

    func testCoopCharacterClaimIsExplicitAndSingleOwner() async throws {
        let initial = CoopStarterCampaign.make()
        let runtime = HostGameRuntime(state: initial)
        let playerID = (try await runtime.registerPlayer(displayName: "Rin", peerID: "rin-device")).id
        _ = try await runtime.approve(playerID: playerID, peerID: "rin-device")
        _ = try await runtime.claimCharacter(playerID: playerID, characterID: CoopStarterCampaign.companionCharacterID)
        let snapshot = await runtime.snapshot()
        XCTAssertEqual(snapshot.party.characters[CoopStarterCampaign.companionCharacterID]?.ownerID, playerID)
        do {
            _ = try await runtime.claimCharacter(playerID: CoopStarterCampaign.hostPlayerID, characterID: CoopStarterCampaign.companionCharacterID)
            XCTFail("A claimed character must not be claimable by another player.")
        } catch {
            XCTAssertTrue(error is CoopRuntimeError)
        }
    }

    func testCoopReconnectPreservesApprovedPlayerAndCharacter() async throws {
        let initial = CoopStarterCampaign.make()
        let runtime = HostGameRuntime(state: initial)
        let playerID = (try await runtime.registerPlayer(displayName: "Rin", peerID: "rin-device")).id
        _ = try await runtime.approve(playerID: playerID, peerID: "rin-device")
        _ = try await runtime.claimCharacter(playerID: playerID, characterID: CoopStarterCampaign.companionCharacterID)

        let reconnected = try await runtime.registerPlayer(displayName: "Rin", playerID: playerID, peerID: "rin-device-reconnected")
        let snapshot = await runtime.snapshot()

        XCTAssertTrue(reconnected.approved)
        XCTAssertEqual(reconnected.characterID, CoopStarterCampaign.companionCharacterID)
        XCTAssertEqual(snapshot.party.players[playerID]?.peerID, "rin-device-reconnected")
    }

    func testCoopErrorsExposeActionableMessages() {
        XCTAssertEqual(CoopRuntimeError("Choose a character before acting.").errorDescription, "Choose a character before acting.")
        XCTAssertEqual(CoopReducerError.invalidEvent("Character is already claimed").errorDescription, "Character is already claimed")
        XCTAssertEqual(CoopReducerError.invalidTurn.errorDescription, "That action is not valid for the current turn.")
    }

    func testCoopHostResponseRoundTripsThroughTransportEnvelope() throws {
        let campaign = CoopStarterCampaign.make()
        let response = CoopHostResponse(
            accepted: false,
            reason: "Your view is out of date. Synchronize before trying again.",
            projection: CoopStateProjection(state: campaign, playerID: CoopStarterCampaign.hostPlayerID)
        )
        let envelope = CoopWireEnvelope(
            sessionID: campaign.campaignID,
            senderPeerID: "host",
            payload: CoopTransportMessage.hostResponse(response)
        )

        let data = try JSONEncoder().encode(envelope)
        let decoded = try JSONDecoder().decode(CoopWireEnvelope<CoopTransportMessage>.self, from: data)

        guard case .hostResponse(let decodedResponse) = decoded.payload else {
            return XCTFail("Expected a host response message")
        }
        XCTAssertEqual(decodedResponse, response)
    }
}
