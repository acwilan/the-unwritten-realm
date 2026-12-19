import Foundation
import XCTest

@MainActor
final class RealmHostTests: XCTestCase {
    func testCustomCampaignAdmissionAndTurnUseAuthoredContent() async throws {
        let example = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "signal-at-low-tide", withExtension: "json"))
        let definition = try CoopCampaignDefinition.read(example)
        let campaign = definition.make(difficulty: .easy, language: .english)
        let character = try XCTUnwrap(campaign.party.characters.values.first)
        let opening = definition.openingEvent(in: .english)
        let runtime = HostGameRuntime(state: campaign, initialEvents: [opening])
        let transport = TestLoopback()
        let service = CoopHostService(runtime: runtime, transport: transport, capacity: 1, autoApprove: true)
        try await service.startDiscovery()
        let player = UUID()
        transport.connect("scout")
        try transport.input(.joinRequest(displayName: "Scout", playerID: player, protocolVersion: 1), from: "scout")
        try await eventually { await runtime.snapshot().party.players[player]?.approved == true }
        try transport.input(.characterClaim(playerID: player, characterID: character.id, commandID: UUID()), from: "scout")
        try await eventually { await runtime.snapshot().party.playerByCharacter[character.id] == player }

        let revision = await runtime.snapshot().revision
        let action = CoopPlayerIntentSubmission(campaignID: campaign.campaignID, playerID: player,
                                                baseRevision: revision, text: "look around")
        try transport.input(.intent(action), from: "scout")
        try await eventually {
            await transport.outputs("scout").contains { if case .hostResponse(let value) = $0 { return value.accepted }; return false }
        }
        let messages = await transport.outputs("scout")
        let response = try XCTUnwrap(messages.compactMap { message in
            if case .hostResponse(let value) = message, value.accepted { return value }
            return nil
        }.last)
        XCTAssertEqual(response.projection.party.characters[character.id]?.name, "Harbor Scout")
        XCTAssertEqual(response.projection.world.scenes["causeway"]?.description, "A narrow path of slick stones leads toward the tower.")
        XCTAssertTrue(response.projection.visibleEvents.contains(opening))
        try await service.stop()
    }

    func testManualAdmissionAndTwoClientsUseWireProtocol() async throws {
        let campaign = CoopStarterCampaign.make(dedicated: true)
        XCTAssertTrue(campaign.party.players.isEmpty)
        XCTAssertTrue(campaign.party.characters.values.allSatisfy { $0.ownerID == nil })
        let transport = TestLoopback()
        let runtime = HostGameRuntime(state: campaign, dice: ScriptedCoopDice([20]), initialEvents: [CoopStarterCampaign.openingEvent])
        let service = CoopHostService(runtime: runtime, transport: transport, capacity: 2)
        try await service.startDiscovery()
        let first = UUID()
        let second = UUID()

        transport.connect("a")
        try transport.input(.joinRequest(displayName: "A", playerID: first, protocolVersion: 1), from: "a")
        try await eventually { await service.status().pending.map(\.id) == [first] }
        let waiting = await transport.outputs("a")
        XCTAssertTrue(waiting.isEmpty)
        try await service.reject(first)
        let rejected = await transport.outputs("a")
        XCTAssertTrue(rejected.contains { if case .admissionNotice = $0 { return true }; return false })
        let empty = await runtime.snapshot()
        XCTAssertTrue(empty.party.players.isEmpty)

        try transport.input(.joinRequest(displayName: "A", playerID: first, protocolVersion: 1), from: "a")
        transport.connect("b")
        try transport.input(.joinRequest(displayName: "B", playerID: second, protocolVersion: 1), from: "b")
        try await eventually { await service.status().pending.count == 2 }
        try await service.approve(first)
        try await service.approve(second)
        try transport.input(.characterClaim(playerID: first, characterID: CoopStarterCampaign.hostCharacterID, commandID: UUID()), from: "b")
        try transport.input(.characterClaim(playerID: first, characterID: CoopStarterCampaign.hostCharacterID, commandID: UUID()), from: "a")
        try transport.input(.characterClaim(playerID: second, characterID: CoopStarterCampaign.companionCharacterID, commandID: UUID()), from: "b")
        try await eventually { await runtime.snapshot().party.playerByCharacter.count == 2 }
        let claimed = await runtime.snapshot()
        XCTAssertEqual(claimed.party.players[first]?.characterID, CoopStarterCampaign.hostCharacterID)

        let action = CoopPlayerIntentSubmission(campaignID: campaign.campaignID, playerID: first, baseRevision: claimed.revision, text: "inspect the bell")
        try transport.input(.intent(action), from: "b")
        try transport.input(.intent(action), from: "a")
        try await eventually {
            await transport.outputs("a").contains { if case .hostResponse(let response) = $0 { return response.accepted }; return false }
        }
        let otherMessages = await transport.outputs("b")
        XCTAssertFalse(otherMessages.contains { if case .hostResponse = $0 { return true }; return false })
        let firstProjection = try XCTUnwrap(otherMessages.compactMap { if case .stateProjection(let value) = $0 { return value }; return nil }.last)
        XCTAssertTrue(firstProjection.visibleEvents.contains { if case .rollResolved = $0.payload { return true }; return false })

        let secondAction = CoopPlayerIntentSubmission(campaignID: campaign.campaignID, playerID: second, baseRevision: firstProjection.revision, text: "look around")
        try transport.input(.intent(secondAction), from: "b")
        try await eventually {
            await transport.outputs("b").contains { if case .hostResponse(let response) = $0 { return response.accepted }; return false }
        }

        transport.drop("a")
        try await eventually { await !service.status().connectedPlayers.contains(first) }
        transport.connect("return")
        try transport.input(.joinRequest(displayName: "A", playerID: first, protocolVersion: 1), from: "return")
        try await eventually { await service.status().pending.first?.id == first }
        try await service.approve(first)
        let restored = await runtime.snapshot()
        XCTAssertEqual(restored.party.players[first]?.characterID, CoopStarterCampaign.hostCharacterID)
        try await service.kick(first)
        let afterKick = await service.status()
        XCTAssertFalse(afterKick.connectedPlayers.contains(first))
        try await service.stop()
        let stopped = await service.status()
        XCTAssertFalse(stopped.advertising)
        XCTAssertTrue(stopped.connectedPlayers.isEmpty)
    }

    func testManagedPlayerActionsAndDiscoveryRecovery() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = TestLoopback()
        let management = HostManagement(options: try HostOptions(["serve", "--data-dir", directory.path])) {
            try RealmHostCLI.prepareSession($0, transport: transport)
        }
        let request = try JSONDecoder().decode(StartCampaign.self, from: Data(#"{"provider":"deterministic"}"#.utf8))
        let started = try await management.start(request)
        let session = try XCTUnwrap(started.session?.id)
        let player = UUID()

        transport.connect("peer")
        let join = CoopTransportMessage.joinRequest(displayName: "Scout", playerID: player, protocolVersion: 1)
        try transport.input(join, from: "peer")
        try await eventually { (try? await management.players(session).pending.first?.id) == player }
        try await management.playerAction(.reject, player: player, session: session)
        let rejected = try await management.players(session)
        XCTAssertTrue(rejected.pending.isEmpty)
        XCTAssertTrue(rejected.admitted.isEmpty)

        try transport.input(join, from: "peer")
        try await eventually { (try? await management.players(session).pending.first?.id) == player }
        try await management.playerAction(.approve, player: player, session: session)
        let approved = try await management.players(session)
        XCTAssertEqual(approved.admitted.first?.id, player)
        XCTAssertEqual(approved.admitted.first?.connected, true)
        try await management.playerAction(.kick, player: player, session: session)
        let kicked = try await management.players(session)
        XCTAssertEqual(kicked.admitted.first?.connected, false)

        transport.fail("Discovery went away")
        try await eventually { await management.status().state == .idle }
        try await management.shutdown()
    }

    func testAutoApprovalAndUnsupportedVersion() async throws {
        let transport = TestLoopback()
        let runtime = HostGameRuntime(state: CoopStarterCampaign.make(dedicated: true))
        let service = CoopHostService(runtime: runtime, transport: transport, capacity: 1, autoApprove: true)
        try await service.startDiscovery()
        let player = UUID()
        transport.connect("peer")
        try transport.input(.joinRequest(displayName: "Peer", playerID: UUID(), protocolVersion: 2), from: "peer")
        try transport.input(.joinRequest(displayName: "Peer", playerID: player, protocolVersion: 1), from: "peer")
        try await eventually { await service.status().connectedPlayers == [player] }
        try await service.stop()
    }

    func testConcurrentTurnsAndPersistedDeduplication() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = JSONCoopCampaignJournalStore(directory: directory)
        let campaign = CoopStarterCampaign.make()
        try store.saveSnapshot(campaign)
        try store.append([CoopStarterCampaign.openingEvent])
        let runtime = HostGameRuntime(state: campaign, interpreter: SlowInterpreter(), initialEvents: [CoopStarterCampaign.openingEvent], store: store)
        let one = submission(campaign)
        let two = submission(campaign)
        async let first = runtime.receive(one)
        async let second = runtime.receive(two)
        let results = await [first, second]
        XCTAssertEqual(results.filter(\.accepted).count, 1)
        let acceptedCommand = results[0].accepted ? one : two
        let snapshot = await runtime.snapshot()
        let loaded = try XCTUnwrap(store.restore())
        XCTAssertEqual(snapshot, loaded.state)
        XCTAssertEqual(loaded.events.first, CoopStarterCampaign.openingEvent)

        try await runtime.save()
        let checkpoint = try XCTUnwrap(store.restore())
        XCTAssertEqual(checkpoint.events.count, loaded.events.count)
        let resumed = HostGameRuntime(state: checkpoint.state, initialEvents: checkpoint.events, store: store)
        let duplicate = await resumed.receive(acceptedCommand)
        XCTAssertTrue(duplicate.duplicate)
        XCTAssertEqual(duplicate.projection.revision, snapshot.revision)
        let next = submission(snapshot)
        let resumedTurn = await resumed.receive(next)
        let originalTurn = await HostGameRuntime(state: snapshot, initialEvents: loaded.events).receive(next)
        XCTAssertEqual(resumedTurn.events.map(\.payload), originalTurn.events.map(\.payload))
    }

    func testUnauthorizedMoveAndInterpretationFailurePreserveState() async {
        let campaign = CoopStarterCampaign.make()
        let move = FixedInterpreter(proposal: .move(actorID: CoopStarterCampaign.companionCharacterID, destination: "cellar"))
        let unauthorized = HostGameRuntime(state: campaign, interpreter: move)
        let denied = await unauthorized.receive(submission(campaign))
        XCTAssertFalse(denied.accepted)
        let afterDenied = await unauthorized.snapshot()
        XCTAssertEqual(afterDenied, campaign)
        let unavailable = HostGameRuntime(state: campaign, interpreter: BrokenInterpreter())
        let failed = await unavailable.receive(submission(campaign))
        let unchanged = await unavailable.snapshot()
        XCTAssertFalse(failed.accepted)
        XCTAssertEqual(unchanged, campaign)
    }

    func testNarrationFailureStillCommitsAndMemoriesStayPrivate() async throws {
        let campaign = CoopStarterCampaign.make()
        let actingPlayer = CoopStarterCampaign.hostPlayerID
        let target = try XCTUnwrap(campaign.world.actors.values.first { $0.kind == .npc })
        let interpreter = FixedInterpreter(proposal: .converse(actorID: CoopStarterCampaign.hostCharacterID, npcID: target.id))
        let runtime = HostGameRuntime(state: campaign, interpreter: interpreter, narrator: MemoryNarrator())
        let response = await runtime.receive(submission(campaign))
        XCTAssertTrue(response.accepted)
        XCTAssertTrue(response.events.contains { if case .narration = $0.payload { return true }; return false })
        let state = await runtime.snapshot()
        XCTAssertEqual(state.npcMemories[target.id]?.first?.text, "PRIVATE MEMORY")
        let bytes = try CoopWireCodec.encode(CoopWireEnvelope(sessionID: UUID(), senderPeerID: "host", payload: .hostResponse(response)))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("PRIVATE MEMORY"))
        let admin = await runtime.projection(for: nil)
        let player = await runtime.projection(for: actingPlayer)
        XCTAssertGreaterThan(admin.visibleEvents.count, player.visibleEvents.count)
        let privateEvent = CommittedCoopEvent(sequence: 0, audience: .players([actingPlayer]), payload: .privateObservation(text: "PRIVATE CLUE", playerID: actingPlayer))
        XCTAssertTrue(CoopStateProjection(state: state, playerID: UUID(), events: [privateEvent]).visibleEvents.isEmpty)
    }

    func testInterruptedWriteIsRejectedAndFailedCommitDoesNotPublish() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = JSONCoopCampaignJournalStore(directory: directory)
        let campaign = CoopStarterCampaign.make()
        try store.saveSnapshot(campaign)
        let partial = Data("{".utf8)
        try partial.write(to: store.journalURL)
        XCTAssertThrowsError(try store.restore())
        let runtime = HostGameRuntime(state: campaign, store: store)
        let response = await runtime.receive(submission(campaign))
        XCTAssertFalse(response.accepted)
        XCTAssertEqual(response.projection.revision, campaign.revision)
        XCTAssertEqual(try Data(contentsOf: store.journalURL), partial)
    }

    func testResumePreservesOwnershipAndShutdownCheckpoint() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = JSONCoopCampaignJournalStore(directory: directory)
        let campaign = CoopStarterCampaign.make(dedicated: true, language: .spanish)
        try store.saveSnapshot(campaign)
        let player = UUID()
        let runtime = HostGameRuntime(state: campaign, store: store)
        _ = try await runtime.admitPlayer(displayName: "Player", playerID: player, peerID: "old", capacity: 2)
        _ = try await runtime.claimCharacter(playerID: player, characterID: CoopStarterCampaign.hostCharacterID)
        let service = CoopHostService(runtime: runtime, transport: TestLoopback(), capacity: 2)
        try await service.startDiscovery()
        try await service.stop()
        let saved = try XCTUnwrap(store.restore())
        XCTAssertEqual(saved.state.language, .spanish)
        XCTAssertEqual(saved.state.party.players[player]?.characterID, CoopStarterCampaign.hostCharacterID)
        let transport = TestLoopback()
        let resumed = CoopHostService(runtime: HostGameRuntime(state: saved.state, initialEvents: saved.events, store: store), transport: transport, capacity: 2)
        try await resumed.startDiscovery()
        transport.connect("new")
        try transport.input(.joinRequest(displayName: "Player", playerID: player, protocolVersion: 1), from: "new")
        try await eventually { await resumed.status().pending.first?.id == player }
        try await resumed.approve(player)
        let projection = await resumed.projection(for: player)
        XCTAssertEqual(projection.party.characters[CoopStarterCampaign.hostCharacterID]?.ownerID, player)
        try await resumed.stop()
    }

    func testShutdownDiscardsInFlightTurnAtDeadline() async throws {
        let campaign = CoopStarterCampaign.make()
        let (starts, start) = AsyncStream<Void>.makeStream()
        let runtime = HostGameRuntime(state: campaign, interpreter: SlowInterpreter(onStart: { start.yield(()) }))
        let transport = TestLoopback()
        let service = CoopHostService(runtime: runtime, transport: transport, localPlayer: CoopStarterCampaign.hostPlayerID, capacity: 2)
        try await service.startDiscovery()
        let action = submission(campaign)
        let processing = Task { try await service.submitLocal(action) }
        var started = starts.makeAsyncIterator()
        _ = await started.next()
        try await service.stop(grace: .zero)
        if let response = try? await processing.value { XCTAssertFalse(response.accepted) }
        let state = await runtime.snapshot()
        XCTAssertEqual(state, campaign)
    }

    func testProviderSelection() throws {
        XCTAssertEqual(try HostProvider.select(.foundationModels, fallback: false, availability: .available), .foundationModels)
        XCTAssertEqual(try HostProvider.select(.deterministic, fallback: false, availability: .unavailable("model not ready")), .deterministic)
        XCTAssertEqual(try HostProvider.select(.foundationModels, fallback: true, availability: .unavailable("model not ready")), .deterministic)
        XCTAssertThrowsError(try HostProvider.select(.foundationModels, fallback: false, availability: .unavailable("model not ready"))) {
            XCTAssertTrue($0.localizedDescription.contains("model not ready"))
        }
    }

    private func submission(_ state: CoopCampaignState) -> CoopPlayerIntentSubmission {
        CoopPlayerIntentSubmission(campaignID: state.campaignID, playerID: CoopStarterCampaign.hostPlayerID, baseRevision: state.revision, text: "inspect the bell")
    }

    func testAIInterpreterRescuesMovementFromInvestigation() async throws {
        let interpreter = AIProviderCoopInterpreter(provider: FixedActionProvider(intent: .investigate))
        let proposal = try await interpreter.interpret(
            submission: CoopPlayerIntentSubmission(campaignID: UUID(), playerID: CoopStarterCampaign.hostPlayerID,
                                                   baseRevision: 0, text: "I descend into the cellar and examine the walls"),
            context: aiContext()
        )
        guard case .move(_, let destination) = proposal.command else {
            return XCTFail("Expected move, got \(proposal.command)")
        }
        XCTAssertEqual(destination, "cellar")
    }

    func testAIInterpreterKeepsConversationWhenSocialIntentNamesAnotherScene() async throws {
        let interpreter = AIProviderCoopInterpreter(provider: FixedActionProvider(intent: .persuade, targetName: "Innkeeper"))
        let proposal = try await interpreter.interpret(
            submission: CoopPlayerIntentSubmission(campaignID: UUID(), playerID: CoopStarterCampaign.hostPlayerID,
                                                   baseRevision: 0, text: "I ask the innkeeper about the cellar"),
            context: aiContext()
        )
        guard case .converse = proposal.command else {
            return XCTFail("Expected converse, got \(proposal.command)")
        }
    }

    func testAIInterpreterMovesWhenUnknownIntentNamesDestination() async throws {
        let interpreter = AIProviderCoopInterpreter(provider: FixedActionProvider(intent: .unknown))
        let proposal = try await interpreter.interpret(
            submission: CoopPlayerIntentSubmission(campaignID: UUID(), playerID: CoopStarterCampaign.hostPlayerID,
                                                   baseRevision: 0, text: "head toward the cellar"),
            context: aiContext()
        )
        guard case .move(_, let destination) = proposal.command else {
            return XCTFail("Expected move, got \(proposal.command)")
        }
        XCTAssertEqual(destination, "cellar")
    }

    private func aiContext() -> CoopVisibleContext {
        let campaign = CoopStarterCampaign.make()
        let scene = campaign.world.scenes["inn"]!
        return CoopVisibleContext(
            playerID: CoopStarterCampaign.hostPlayerID,
            ownActorID: CoopStarterCampaign.hostCharacterID,
            scene: scene,
            actors: Array(campaign.world.actors.values),
            publicFacts: [],
            language: .english,
            recentNarration: [],
            sceneNames: campaign.world.scenes.mapValues { $0.name }
        )
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func eventually(_ check: () async -> Bool) async throws {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(3))
        while clock.now < end {
            if await check() { return }
            try await clock.sleep(for: .milliseconds(10))
        }
        throw CoopRuntimeError("Timed out waiting for the host event.")
    }
}

private struct SlowInterpreter: CoopIntentInterpreting {
    var onStart: @Sendable () -> Void = {}

    func interpret(submission: CoopPlayerIntentSubmission, context: CoopVisibleContext) async throws -> CoopActionProposal {
        onStart()
        try await Task.sleep(for: .milliseconds(50))
        return try await DeterministicCoopInterpreter().interpret(submission: submission, context: context)
    }
}

private struct FixedInterpreter: CoopIntentInterpreting {
    let proposal: CoopCommand
    func interpret(submission: CoopPlayerIntentSubmission, context: CoopVisibleContext) async throws -> CoopActionProposal {
        CoopActionProposal(command: proposal)
    }
}

private struct BrokenInterpreter: CoopIntentInterpreting {
    func interpret(submission: CoopPlayerIntentSubmission, context: CoopVisibleContext) async throws -> CoopActionProposal {
        throw AIProviderError.unavailable
    }
}

private struct FixedActionProvider: AIProvider {
    let intent: ActionIntent
    var targetName: String? = nil

    func interpret(command: PlayerCommand, context: DMContext) async throws -> InterpretedAction {
        InterpretedAction(intent: intent, targetName: targetName, approach: command.rawText, desiredOutcome: "")
    }

    func narrate(context: NarrationContext) async throws -> String { "" }
    func extractMemories(context: NarrationContext) async throws -> [MemoryCandidate] { [] }
}

private struct MemoryNarrator: CoopOutcomeNarrating {
    func narrate(context: CoopNarrationContext) async throws -> String { throw AIProviderError.unavailable }
    func extractMemories(context: CoopNarrationContext, priorMemories: [MemoryCandidate]) async throws -> [MemoryCandidate] {
        [MemoryCandidate(subject: "bell", participants: [], importance: 4, emotionalAssociation: "worry", text: "PRIVATE MEMORY")]
    }
}

private final class TestLoopback: CoopGameTransport {
    let events: AsyncStream<CoopTransportEvent>
    private let stream: AsyncStream<CoopTransportEvent>.Continuation
    private let mailbox = Mailbox()
    let peerID = "host"

    init() {
        (events, stream) = AsyncStream.makeStream()
    }

    func connect(_ peer: CoopPeerID) { stream.yield(.connected(peerID: peer)) }
    func fail(_ reason: String) { stream.yield(.failed(reason)) }
    func drop(_ peer: CoopPeerID) { stream.yield(.disconnected(peerID: peer)) }
    func startHosting() async throws {}
    func startBrowsing() async throws {}
    func invite(peerID: CoopPeerID) async throws { connect(peerID) }
    func disconnect() async { stream.finish() }

    func input(_ message: CoopTransportMessage, from peer: CoopPeerID) throws {
        let bytes = try CoopWireCodec.encode(CoopWireEnvelope(sessionID: UUID(), senderPeerID: "untrusted-envelope-sender", payload: message))
        stream.yield(.received(peerID: peer, data: bytes))
    }

    func outputs(_ peer: CoopPeerID) async -> [CoopTransportMessage] { await mailbox.messages[peer] ?? [] }

    func send(_ data: Data, to recipients: CoopRecipientSet, reliability: CoopReliability) async throws {
        guard case .peers(let peers) = recipients else { throw CoopRuntimeError("Expected a targeted projection.") }
        let message = try CoopWireCodec.decode(data).payload
        await mailbox.store(message, for: peers)
    }

    private actor Mailbox {
        var messages: [CoopPeerID: [CoopTransportMessage]] = [:]
        func store(_ message: CoopTransportMessage, for peers: Set<CoopPeerID>) {
            for peer in peers { messages[peer, default: []].append(message) }
        }
    }
}
