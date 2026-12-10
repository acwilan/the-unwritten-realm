import Foundation

public struct CoopDiceResult: Codable, Equatable, Sendable {
    public let expression: String
    public let dice: [Int]
    public let modifier: Int
    public let total: Int
    public init(expression: String, dice: [Int], modifier: Int, total: Int) { self.expression = expression; self.dice = dice; self.modifier = modifier; self.total = total }
}

public protocol CoopDiceRolling: Sendable {
    mutating func rollD20(modifier: Int) -> CoopDiceResult
}

public struct SeededCoopDice: CoopDiceRolling, Sendable {
    private var state: UInt64
    public init(seed: UInt64) { state = seed == 0 ? 1 : seed }
    static func advance(_ state: UInt64) -> UInt64 {
        6364136223846793005 &* (state == 0 ? 1 : state) &+ 1442695040888963407
    }
    public mutating func rollD20(modifier: Int) -> CoopDiceResult {
        state = Self.advance(state)
        let value = Int((state >> 32) % 20) + 1
        return CoopDiceResult(expression: "d20", dice: [value], modifier: modifier, total: value + modifier)
    }
}

public struct ScriptedCoopDice: CoopDiceRolling, Sendable {
    private var values: [Int]
    private var index = 0
    public init(_ values: [Int]) { self.values = values }
    public mutating func rollD20(modifier: Int) -> CoopDiceResult {
        let value = min(20, max(1, values.isEmpty ? 1 : values[index % values.count])); index += 1
        return CoopDiceResult(expression: "d20", dice: [value], modifier: modifier, total: value + modifier)
    }
}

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
    public let difficulty: CampaignDifficulty
    public let revision: UInt64
    public let phase: CoopPlayPhase
    public let party: CoopPartyState
    public let world: CoopWorldState
    public let encounter: CoopEncounterState?
    public let visibleEvents: [CommittedCoopEvent]

    public init(state: CoopCampaignState, playerID: CoopPlayerID?, events: [CommittedCoopEvent] = []) {
        campaignID = state.campaignID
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

/// The single serialization point for authoritative state, validation, dice, and commits.
public actor HostGameRuntime {
    private var state: CoopCampaignState
    private var dice: any CoopDiceRolling
    private let interpreter: any CoopIntentInterpreting
    private let narrator: any CoopOutcomeNarrating
    public typealias Diagnostic = @Sendable (UUID, String, Double?, String?) -> Void
    private let store: (any CoopCampaignJournalStore)?
    private let diagnostic: Diagnostic
    private var journal: [CommittedCoopEvent]
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var closed = false

    public init(state: CoopCampaignState, interpreter: any CoopIntentInterpreting = DeterministicCoopInterpreter(), narrator: any CoopOutcomeNarrating = TemplateCoopNarrator(), dice: (any CoopDiceRolling)? = nil, initialEvents: [CommittedCoopEvent] = [], store: (any CoopCampaignJournalStore)? = nil, diagnostic: @escaping Diagnostic = { _, _, _, _ in }) {
        self.state = state
        self.interpreter = interpreter
        self.narrator = narrator
        self.dice = dice ?? SeededCoopDice(seed: state.rngState)
        self.journal = initialEvents
        self.store = store
        self.diagnostic = diagnostic
    }

    public func snapshot() -> CoopCampaignState { state }
    public func committedEvents(after sequence: UInt64 = 0) -> [CommittedCoopEvent] { journal.filter { $0.sequence > sequence } }
    public func projection(for playerID: CoopPlayerID?) -> CoopStateProjection { CoopStateProjection(state: state, playerID: playerID, events: journal) }
    public func save() throws { try store?.saveSnapshot(state) }

    public func close() throws {
        closed = true
        try save()
    }

    private func acquire() async {
        if locked {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            locked = true
        }
    }

    private func release() {
        if waiters.isEmpty { locked = false }
        else { waiters.removeFirst().resume() }
    }

    private func publish(_ draft: CoopTurnDraft) throws {
        guard !closed else { throw CoopRuntimeError("The host is shutting down.") }
        try store?.append(draft.events)
        state = draft.state
        dice = draft.dice
        journal.append(contentsOf: draft.events)
    }

    public func registerPlayer(displayName: String, playerID: CoopPlayerID = UUID(), peerID: CoopPeerID) async throws -> CoopPlayer {
        try await updatePlayer(displayName: displayName, playerID: playerID, peerID: peerID, admit: false)
    }

    public func admitPlayer(displayName: String, playerID: CoopPlayerID, peerID: CoopPeerID, capacity: Int) async throws -> CoopPlayer {
        try await updatePlayer(displayName: displayName, playerID: playerID, peerID: peerID, admit: true, capacity: capacity)
    }

    private func updatePlayer(displayName: String, playerID: CoopPlayerID, peerID: CoopPeerID, admit: Bool, capacity: Int = 6) async throws -> CoopPlayer {
        await acquire()
        defer { release() }
        var draft = CoopTurnDraft(state: state, dice: dice)
        let existing = state.party.players[playerID]
        if existing == nil {
            guard state.party.players.count < capacity else { throw CoopRuntimeError("This campaign has reached its player capacity.") }
            _ = try draft.commit(.playerRegistered(playerID: playerID, displayName: displayName, peerID: peerID), audience: .everyone)
        }
        if admit || (existing?.approved == true && existing?.peerID != peerID) {
            _ = try draft.commit(.playerApproved(playerID: playerID, peerID: peerID), audience: .everyone)
        }
        try publish(draft)
        guard let player = state.party.players[playerID] else { throw CoopRuntimeError("Unknown player.") }
        return player
    }

    public func approve(playerID: CoopPlayerID, peerID: CoopPeerID) async throws -> CommittedCoopEvent {
        await acquire()
        defer { release() }
        var draft = CoopTurnDraft(state: state, dice: dice)
        let event = try draft.commit(.playerApproved(playerID: playerID, peerID: peerID), audience: .everyone)
        try publish(draft)
        return event
    }

    public func claimCharacter(playerID: CoopPlayerID, characterID: CoopCharacterID, commandID: UUID = UUID()) async throws -> CommittedCoopEvent {
        await acquire()
        defer { release() }
        guard !closed, state.party.players[playerID]?.approved == true else { throw CoopRuntimeError("This player has not been approved by the host.") }
        if let prior = journal.first(where: { event in
            guard event.causedBy == commandID, case .characterClaimed(let owner, let character) = event.payload else { return false }
            return owner == playerID && character == characterID
        }) { return prior }
        guard !journal.contains(where: { $0.causedBy == commandID }) else { throw CoopRuntimeError("That command ID has already been used.") }
        guard let character = state.party.characters[characterID] else { throw CoopRuntimeError("That character is not available.") }
        guard character.ownerID == nil else { throw CoopRuntimeError("That character is already claimed.") }
        guard state.party.players[playerID]?.characterID == nil else { throw CoopRuntimeError("This player already has a character.") }
        var draft = CoopTurnDraft(state: state, dice: dice)
        let event = try draft.commit(.characterClaimed(playerID: playerID, characterID: characterID), audience: .everyone, causedBy: commandID)
        try publish(draft)
        return event
    }

    public func receive(_ submission: CoopPlayerIntentSubmission) async -> CoopHostResponse {
        await acquire()
        defer { release() }
        let playerID = submission.playerID
        let commandID = submission.commandID
        func reject(_ reason: String) -> CoopHostResponse {
            CoopHostResponse(accepted: false, reason: reason, projection: projection(for: playerID))
        }
        guard !closed else { return reject("The host is shutting down.") }
        guard submission.campaignID == state.campaignID else { return reject("This command belongs to another campaign.") }
        guard let player = state.party.players[playerID], player.approved else { return reject("The host has not approved this player.") }
        if let index = journal.firstIndex(where: { event in
            guard event.causedBy == commandID, case .playerIntent(let owner, _) = event.payload else { return false }
            return owner == playerID
        }) {
            let events = journal[index...].prefix { $0.causedBy == commandID }.filter { $0.audience.includes(playerID) }
            return CoopHostResponse(accepted: true, events: events, projection: projection(for: playerID), duplicate: true)
        }
        guard !journal.contains(where: { $0.causedBy == commandID }) else { return reject("That command ID has already been used.") }
        guard let characterID = player.characterID, let character = state.party.characters[characterID] else { return reject("Choose a character before acting.") }
        guard submission.baseRevision == state.revision else { return reject("Your view is out of date. Synchronize before trying again.") }
        guard !submission.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, submission.text.utf8.count <= 2000 else {
            return reject("Enter a command of at most 2,000 UTF-8 bytes.")
        }
        guard let scene = state.world.scenes[character.sceneID] else { return reject("The current scene is missing.") }
        let recent = journal.reversed().lazy.compactMap { event -> String? in
            guard case .everyone = event.audience, case .narration(let text) = event.payload else { return nil }
            return String(text.prefix(250))
        }.prefix(3).reversed()
        let context = CoopVisibleContext(playerID: playerID, ownActorID: characterID, scene: scene,
                                         actors: state.world.actors.values.filter { $0.sceneID == scene.id },
                                         publicFacts: Array(state.world.facts.sorted().prefix(8)),
                                         language: state.language, recentNarration: Array(recent))
        diagnostic(commandID, "playerCommand", nil, submission.text)
        let started = Date()
        let proposal: CoopActionProposal
        do {
            proposal = try await interpreter.interpret(submission: submission, context: context)
            diagnostic(commandID, "interpreted", Date().timeIntervalSince(started), String(describing: proposal.command))
        } catch {
            diagnostic(commandID, "interpretationFailed", Date().timeIntervalSince(started), nil)
            return reject("The host could not interpret that action. Try rephrasing it.")
        }
        guard !proposal.needsClarification else { return reject("Please clarify what you want to do.") }
        do {
            var draft = CoopTurnDraft(state: state, dice: dice)
            _ = try draft.commit(.playerIntent(playerID: playerID, text: submission.text), audience: .everyone, causedBy: commandID)
            let resolved = try draft.resolve(proposal.command, characterID: characterID, commandID: commandID)
            var npc: CoopActor?
            if case .converse(_, let id) = proposal.command { npc = state.world.actors[id] }
            let narrationContext = CoopNarrationContext(submission: submission, context: context, events: resolved, targetNPC: npc)
            let narrationStarted = Date()
            let narrative: String
            do {
                narrative = try await narrator.narrate(context: narrationContext)
                diagnostic(commandID, "narrated", Date().timeIntervalSince(narrationStarted), narrative)
            } catch {
                diagnostic(commandID, "narrationFailed", Date().timeIntervalSince(narrationStarted), nil)
                narrative = try await TemplateCoopNarrator().narrate(context: narrationContext)
            }
            _ = try draft.commit(.narration(text: String(narrative.prefix(1500))), audience: .everyone, causedBy: commandID)
            if let npc, !closed {
                do {
                    let priorMemories = state.npcMemories[npc.id] ?? []
                    var seen = Set(priorMemories.map(\.text))
                    let candidates = try await narrator.extractMemories(context: narrationContext, priorMemories: Array(priorMemories.suffix(3)))
                    let memories = candidates.compactMap { candidate -> MemoryCandidate? in
                        let text = String(candidate.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240))
                        guard !text.isEmpty, (3...5).contains(candidate.importance), seen.insert(text).inserted else { return nil }
                        return MemoryCandidate(subject: String(candidate.subject.prefix(100)), participants: [playerID.uuidString, npc.id.uuidString], importance: candidate.importance, emotionalAssociation: String(candidate.emotionalAssociation.prefix(50)), text: text)
                    }
                    if !memories.isEmpty {
                        _ = try draft.commit(.npcMemoriesRecorded(npcID: npc.id, memories: Array(memories.prefix(3))), audience: .hostOnly, causedBy: commandID)
                    }
                } catch {
                    diagnostic(commandID, "memoryExtractionFailed", nil, nil)
                }
            }
            try publish(draft)
            for event in resolved {
                if case .rollResolved(_, let dice, let modifier, let total, _) = event.payload {
                    diagnostic(commandID, "rollResolved", nil, "dice=\(dice) modifier=\(modifier) total=\(total)")
                }
            }
            diagnostic(commandID, "committed", nil, "revision=\(state.revision)")
            return CoopHostResponse(accepted: true, events: draft.events.filter { $0.audience.includes(playerID) }, projection: projection(for: playerID))
        } catch let error as CoopRuntimeError {
            return reject(error.message)
        } catch let error as CoopReducerError {
            return reject(error.localizedDescription)
        } catch {
            diagnostic(commandID, "commitFailed", nil, nil)
            return reject("The host could not save the turn.")
        }
    }
}

private struct CoopTurnDraft {
    var state: CoopCampaignState
    var dice: any CoopDiceRolling
    var events: [CommittedCoopEvent] = []

    mutating func resolve(_ command: CoopCommand, characterID: CoopCharacterID, commandID: UUID) throws -> [CommittedCoopEvent] {
        guard let character = state.party.characters[characterID] else { throw CoopRuntimeError("Character is missing.") }
        guard state.phase != .paused, state.world.actors[characterID]?.isDefeated == false else {
            throw CoopRuntimeError("That character cannot act right now.")
        }
        if state.phase == .initiative, state.encounter?.activeActorID != characterID {
            throw CoopRuntimeError("It is not that character's turn.")
        }
        switch command {
        case .move(let actorID, let destination):
            guard actorID == characterID else { throw CoopRuntimeError("That actor is not available.") }
            guard state.world.scenes[character.sceneID]?.exits.contains(destination) == true else { throw CoopRuntimeError("That destination is not connected to this scene.") }
            var events = [try commit(.actorMoved(actorID: actorID, sceneID: destination, zone: .nearby), audience: .everyone, causedBy: commandID)]
            if state.phase == .freePlay && state.world.actors.values.contains(where: { $0.kind == .hostile && $0.sceneID == destination && !$0.isDefeated }) {
                events.append(contentsOf: try startEncounter(causedBy: commandID))
            }
            return events
        case .converse(let actorID, let npcID):
            guard actorID == characterID, let npc = state.world.actors[npcID], npc.kind == .npc,
                  npc.sceneID == character.sceneID, !npc.isDefeated else {
                throw CoopRuntimeError("That NPC is not available for conversation.")
            }
            return try resolve(.attempt(actorID: actorID, attribute: .presence, difficulty: 11, reason: "conversation"), characterID: characterID, commandID: commandID)
        case .attempt(let actorID, let attribute, let difficulty, let reason):
            guard actorID == characterID else { throw CoopRuntimeError("You may only control your own character.") }
            let result = dice.rollD20(modifier: character.modifier(for: attribute))
            let targetDifficulty = state.difficulty.adjustedTarget(min(30, max(1, difficulty)))
            var events = [try commit(.rollResolved(expression: result.expression, dice: result.dice, modifier: result.modifier, total: result.total, reason: reason), audience: .everyone, causedBy: commandID)]
            if result.total >= targetDifficulty { events.append(try commit(.worldFactDiscovered(fact: "A successful \(attribute.rawValue) check revealed progress."), audience: .everyone, causedBy: commandID)) }
            return events
        case .attack(let actorID, let targetID):
            guard state.phase == .initiative, state.encounter?.activeActorID == actorID else { throw CoopRuntimeError("It is not that character's turn.") }
            guard actorID == characterID, let target = state.world.actors[targetID], target.kind == .hostile, !target.isDefeated, target.sceneID == character.sceneID, target.zone != .outOfScene, target.zone != .distant else { throw CoopRuntimeError("That target cannot be attacked.") }
            let result = dice.rollD20(modifier: character.modifier(for: .might))
            let targetDefense = state.difficulty.adjustedTarget(target.defense)
            var events = [try commit(.rollResolved(expression: result.expression, dice: result.dice, modifier: result.modifier, total: result.total, reason: "attack"), audience: .everyone, causedBy: commandID)]
            if result.total >= targetDefense {
                events.append(try commit(.damageApplied(targetID: targetID, amount: 2), audience: .everyone, causedBy: commandID))
                if state.world.actors.values.filter({ $0.kind == .hostile && !$0.isDefeated }).isEmpty { events.append(try commit(.initiativeEnded, audience: .everyone, causedBy: commandID)) }
            }
            return events
        case .endTurn(let actorID):
            guard actorID == characterID, state.phase == .initiative, state.encounter?.activeActorID == actorID else { throw CoopRuntimeError("Only the active combatant may end the turn.") }
            guard let encounter = state.encounter, let next = encounter.entries[(encounter.activeIndex + 1) % encounter.entries.count].actorID as CoopActorID? else { throw CoopRuntimeError("The encounter has no next turn.") }
            let round = encounter.activeIndex + 1 >= encounter.entries.count ? encounter.round + 1 : encounter.round
            return [try commit(.turnEnded(actorID: actorID, nextActorID: next, round: round), audience: .everyone, causedBy: commandID)]
        }
    }

    mutating func commit(_ payload: CoopGameEvent, audience: CoopEventAudience, causedBy: UUID? = nil) throws -> CommittedCoopEvent {
        let event = CommittedCoopEvent(sequence: state.revision + 1, causedBy: causedBy, audience: audience, payload: payload)
        state = try state.reduced(by: payload); events.append(event); return event
    }

    private mutating func startEncounter(causedBy: UUID) throws -> [CommittedCoopEvent] {
        let actorIDs = state.world.actors.values.filter { $0.sceneID == state.world.currentSceneID && !$0.isDefeated && ($0.kind == .player || $0.kind == .hostile) }.map(\.id).sorted { $0.uuidString < $1.uuidString }
        guard !actorIDs.isEmpty else { throw CoopRuntimeError("The encounter has no combatants.") }
        var entries: [InitiativeEntry] = []
        var events: [CommittedCoopEvent] = []
        for actorID in actorIDs {
            let result = dice.rollD20(modifier: 0)
            entries.append(InitiativeEntry(actorID: actorID, total: result.total))
            events.append(try commit(.rollResolved(expression: result.expression, dice: result.dice, modifier: result.modifier, total: result.total, reason: "initiative"), audience: .everyone, causedBy: causedBy))
        }
        entries.sort { $0.total == $1.total ? $0.actorID.uuidString < $1.actorID.uuidString : $0.total > $1.total }
        events.append(try commit(.initiativeStarted(entries: entries), audience: .everyone, causedBy: causedBy))
        return events
    }

}

public struct DeterministicCoopInterpreter: CoopIntentInterpreting {
    public init() {}
    public func interpret(submission: CoopPlayerIntentSubmission, context: CoopVisibleContext) async throws -> CoopActionProposal {
        let text = submission.text.lowercased()
        let ownActor = context.ownActorID ?? context.actors.first(where: { $0.kind == .player })?.id ?? UUID()
        if text.contains("end turn") || text == "done" { return CoopActionProposal(command: .endTurn(actorID: ownActor)) }
        if text.contains("attack") || text.contains("fight") {
            guard let target = context.actors.first(where: { $0.kind == .hostile }) else { return CoopActionProposal(command: .attempt(actorID: ownActor, attribute: .might, difficulty: 10, reason: "attack"), confidence: 0.6) }
            return CoopActionProposal(command: .attack(actorID: ownActor, targetID: target.id))
        }
        if let destination = context.scene.exits.first(where: { text.contains($0.replacingOccurrences(of: "_", with: " ")) }) {
            return CoopActionProposal(command: .move(actorID: ownActor, destination: destination))
        }
        if let npc = context.actors.first(where: { $0.kind == .npc && text.contains($0.name.lowercased()) }),
           ["ask", "talk", "convince", "persuade"].contains(where: text.contains) {
            return CoopActionProposal(command: .converse(actorID: ownActor, npcID: npc.id))
        }
        let attribute: CoopAttribute = text.contains("convince") || text.contains("persuade") ? .presence : (text.contains("look") || text.contains("inspect") ? .insight : .finesse)
        return CoopActionProposal(command: .attempt(actorID: ownActor, attribute: attribute, difficulty: 11, reason: "\(attribute.rawValue) check"))
    }
}

/// Adapts the existing Foundation Models-backed application service to the
/// co-op proposal boundary. The adapter only converts prose into a proposal;
/// the host runtime still validates targets, turns, rolls, and state changes.
public struct AIProviderCoopInterpreter: CoopIntentInterpreting {
    private let provider: any AIProvider
    public init(provider: any AIProvider) { self.provider = provider }

    public func interpret(submission: CoopPlayerIntentSubmission, context: CoopVisibleContext) async throws -> CoopActionProposal {
        guard let actorID = context.ownActorID else { throw CoopRuntimeError("Choose a character before acting.") }
        let input = submission.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if input == "end turn" || input == "done" { return CoopActionProposal(command: .endTurn(actorID: actorID)) }
        let action = try await provider.interpret(command: PlayerCommand(id: submission.commandID, rawText: submission.text), context: context.dmContext())
        switch action.intent {
        case .travel:
            if let destination = action.destinationID { return CoopActionProposal(command: .move(actorID: actorID, destination: destination)) }
        case .attack:
            if let target = context.target(for: action, kind: .hostile) {
                return CoopActionProposal(command: .attack(actorID: actorID, targetID: target.id))
            }
        case .social, .persuade, .deceive:
            if let target = context.target(for: action, kind: .npc) {
                return CoopActionProposal(command: .converse(actorID: actorID, npcID: target.id))
            }
            return CoopActionProposal(command: .attempt(actorID: actorID, attribute: .presence, difficulty: 11, reason: "social check"))
        case .investigate, .explore:
            return CoopActionProposal(command: .attempt(actorID: actorID, attribute: .insight, difficulty: 11, reason: "investigation"))
        default:
            break
        }
        return CoopActionProposal(command: .attempt(actorID: actorID, attribute: .insight, difficulty: 11, reason: ""), needsClarification: true)
    }
}

public struct FallbackCoopInterpreter: CoopIntentInterpreting {
    private let primary: any CoopIntentInterpreting
    private let fallback: any CoopIntentInterpreting
    private let onFailure: @Sendable (UUID) -> Void

    public init(primary: any CoopIntentInterpreting, fallback: any CoopIntentInterpreting, onFailure: @escaping @Sendable (UUID) -> Void = { _ in }) {
        self.primary = primary
        self.fallback = fallback
        self.onFailure = onFailure
    }

    public func interpret(submission: CoopPlayerIntentSubmission, context: CoopVisibleContext) async throws -> CoopActionProposal {
        do { return try await primary.interpret(submission: submission, context: context) }
        catch {
            onFailure(submission.commandID)
            return try await fallback.interpret(submission: submission, context: context)
        }
    }
}

public struct TemplateCoopNarrator: CoopOutcomeNarrating {
    public init() {}
    public func narrate(context: CoopNarrationContext) async throws -> String {
        let scene = context.context.scene.name
        if let event = context.events.last(where: { if case .rollResolved = $0.payload { return true }; return false }) {
            if case .rollResolved(_, _, _, let total, let reason) = event.payload { return "In \(scene), the party's \(reason) resolves with a total of \(total)." }
        }
        if let movement = context.events.first(where: { if case .actorMoved = $0.payload { return true }; return false }), case .actorMoved(_, let destination, _) = movement.payload { return "The party leaves \(scene) and moves toward \(destination)." }
        return "The party's choice changes the situation in \(scene)."
    }
}

public struct AIProviderCoopNarrator: CoopOutcomeNarrating {
    private let provider: any AIProvider
    public init(provider: any AIProvider) { self.provider = provider }
    public func narrate(context: CoopNarrationContext) async throws -> String {
        try await provider.narrate(context: makeContext(context))
    }

    public func extractMemories(context: CoopNarrationContext, priorMemories: [MemoryCandidate]) async throws -> [MemoryCandidate] {
        let memories = priorMemories.map { Memory(subject: $0.subject, participants: $0.participants, importance: $0.importance, emotionalAssociation: $0.emotionalAssociation, text: $0.text) }
        return try await provider.extractMemories(context: makeContext(context, privateMemories: memories))
    }

    private func makeContext(_ context: CoopNarrationContext, privateMemories: [Memory] = []) -> NarrationContext {
        let dm = context.context.dmContext(target: context.targetNPC, privateMemories: privateMemories)
        let command = PlayerCommand(id: context.submission.commandID, rawText: context.submission.text)
        let action = InterpretedAction(intent: context.targetNPC == nil ? .explore : .social, approach: command.rawText, desiredOutcome: "resolve the party's intention")
        let explanation = context.events.map { event -> String in
            switch event.payload {
            case .rollResolved(let expression, _, _, let total, _): return "\(expression) check total: \(total)."
            case .actorMoved(_, let scene, _): return "Moved to \(scene)."
            case .damageApplied(_, let amount): return "Target took \(amount) damage."
            case .worldFactDiscovered(let fact): return fact
            case .initiativeStarted: return "Combat began."
            case .initiativeEnded: return "Combat ended."
            case .turnEnded: return "The combatant ended their turn."
            default: return ""
            }
        }.joined(separator: " ")
        let resolution = ActionResolution(isValid: true, explanation: String(explanation.prefix(900)), targetNPCID: context.targetNPC?.id.uuidString)
        return NarrationContext(dm: dm, command: command, action: action, resolution: resolution, events: [])
    }
}

private extension CoopVisibleContext {
    func target(for action: InterpretedAction, kind: CoopActorKind) -> CoopActor? {
        actors.first { actor in
            guard actor.kind == kind else { return false }
            return action.targetID.flatMap(UUID.init(uuidString:)) == actor.id ||
                action.targetName?.caseInsensitiveCompare(actor.name) == .orderedSame
        }
    }

    func dmContext(target: CoopActor? = nil, privateMemories: [Memory] = []) -> DMContext {
        let location = Location(id: scene.id, name: scene.name, description: scene.description, exits: scene.exits, npcIDs: [])
        let player = PlayerCharacter(name: "Co-op player", level: 1, hitPoints: 10, maxHitPoints: 10, attributes: [:], inventory: [])
        let candidates = target.map { [$0] } ?? actors.filter { $0.kind != .player }
        let nearby = candidates.prefix(12).map {
            NPCContext(id: $0.id.uuidString, name: $0.name, role: $0.kind.rawValue, personality: [], disposition: 0, knownFacts: [], memories: $0.id == target?.id ? privateMemories : [])
        }
        return DMContext(language: language, location: location, player: player, nearbyNPCs: nearby, activeQuest: nil, relevantFacts: publicFacts,
                         recentConversation: recentNarration.map { ConversationEntry(speaker: .narrator, text: $0) })
    }
}

public struct FallbackCoopNarrator: CoopOutcomeNarrating {
    private let primary: any CoopOutcomeNarrating
    private let fallback: any CoopOutcomeNarrating
    public init(primary: any CoopOutcomeNarrating, fallback: any CoopOutcomeNarrating) { self.primary = primary; self.fallback = fallback }
    public func narrate(context: CoopNarrationContext) async throws -> String {
        do { return try await primary.narrate(context: context) }
        catch { return try await fallback.narrate(context: context) }
    }
}
