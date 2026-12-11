import XCTest

final class PlayerTests: XCTestCase {
    @MainActor
    func testDiscoveryExactNameAndAmbiguity() throws {
        let peers = ["a": "Test Realm 31AB", "b": "Test Realm 0002"]
        XCTAssertThrowsError(try PlayerSession.chooseHost("Test Realm", from: peers))
        XCTAssertEqual(try PlayerSession.chooseHost("Test Realm 31AB", from: peers), "a")
        XCTAssertEqual(try PlayerSession.chooseHost("Test Realm", from: ["a": peers["a"]!]), "a")
        XCTAssertEqual(try PlayerSession.chooseHost("Test Realm", from: peers.merging(["c": "Test Realm"]) { first, _ in first }), "c")
        XCTAssertThrowsError(try PlayerSession.chooseHost("Absent", from: peers))
    }

    func testJSONLRoundTripAndCorrelation() throws {
        let id = UUID()
        let character = UUID()
        struct Selection: Encodable { let characterID: UUID }
        let bytes = try PlayerJSON.encode("select_character", Selection(characterID: character), request: id)
        XCTAssertEqual(bytes.last, 10)
        XCTAssertEqual(bytes.filter { $0 == 10 }.count, 1)
        let request = try PlayerRequest.decode(String(decoding: bytes, as: UTF8.self))
        XCTAssertEqual(request.version, 1)
        XCTAssertEqual(request.type, "select_character")
        XCTAssertEqual(request.requestID, id)
        XCTAssertEqual(request.payload.characterID, character)
    }
}

@MainActor
final class PlayerSessionTests: XCTestCase {
    func testTwoPlayersAdmissionClaimsTurnsAndReconnect() async throws {
        let world = CoopStarterCampaign.make(dedicated: true)
        let privateEvent = CommittedCoopEvent(sequence: 2, audience: .hostOnly, payload: .narration(text: "host-only text"))
        let network = PlayerLoopback(replaceHostSessionIDs: true)
        let runtime = HostGameRuntime(state: world, dice: ScriptedCoopDice([15]),
                                      initialEvents: [CoopStarterCampaign.openingEvent, privateEvent])
        let host = CoopHostService(runtime: runtime, transport: network.host(), capacity: 2)
        try await host.startDiscovery()

        let first = Client(network)
        let second = Client(network)
        await first.session.connect()
        await second.session.connect()
        try await eventually { await host.status().pending.count == 2 }
        XCTAssertFalse(first.has("projection"))
        try await host.reject(second.id)
        try await eventually { second.has("admission", field: "status", value: "denied") }
        await first.send("submit_action", payload: ["text": "inspect the bell"])
        XCTAssertTrue(first.has("error", field: "code", value: "not_admitted"))
        try await host.approve(first.id)
        try await eventually { first.has("projection") }
        XCTAssertFalse(first.lines.joined().contains("host-only text"))

        let returning = Client(network, id: second.id)
        await returning.session.connect()
        try await eventually { await host.status().pending.map(\.id) == [second.id] }
        try await host.approve(second.id)
        try await eventually { returning.has("projection") }
        let character = CoopStarterCampaign.hostCharacterID
        let claim = await first.send("select_character", payload: ["character_id": character.uuidString])
        try await eventually { first.has("character_selected", request: claim) }
        let collision = await returning.send("select_character", payload: ["character_id": character.uuidString])
        try await eventually { returning.has("error", request: collision, field: "code", value: "host_rejected") }
        let companion = CoopStarterCampaign.companionCharacterID
        let otherClaim = await returning.send("select_character", payload: ["character_id": companion.uuidString])
        try await eventually { returning.has("character_selected", request: otherClaim) }
        try await eventually { first.latestRevision == returning.latestRevision }

        for (player, observer) in [(first, returning), (returning, first), (first, returning), (returning, first)] {
            let request = await player.send("submit_action", payload: ["text": "inspect the bell"])
            try await eventually { player.has("turn_resolved", request: request, field: "turn_id", value: request.uuidString) }
            try await eventually {
                observer.latestRevision == player.latestRevision &&
                observer.has("dice_outcome", field: "turn_id", value: request.uuidString)
            }
            XCTAssertEqual(player.messages.filter { $0["type"] as? String == "dice_outcome" &&
                ($0["payload"] as? [String: Any])?["turn_id"] as? String == request.uuidString }.count, 1)
        }

        let previousStoryCount = first.messages.filter { $0["type"] as? String == "narration" }.count
        let reconnect = await first.send("reconnect")
        try await eventually { await host.status().pending.map(\.id) == [first.id] }
        try await host.approve(first.id)
        try await eventually { first.has("connection", request: reconnect, field: "phase", value: "reconnected") }
        XCTAssertTrue(first.has("projection", field: "character_id", value: character.uuidString))
        XCTAssertEqual(first.messages.filter { $0["type"] as? String == "narration" }.count, previousStoryCount)
        await first.session.stop(reason: "test")
        await returning.session.stop(reason: "test")
        try await host.stop()
    }

    func testUnconfirmedActionRequiresReconnectWithoutReplaying() async throws {
        let network = PlayerLoopback()
        let runtime = HostGameRuntime(state: CoopStarterCampaign.make(dedicated: true))
        let host = CoopHostService(runtime: runtime, transport: network.host(), capacity: 2, autoApprove: true)
        try await host.startDiscovery()
        let player = Client(network)
        await player.session.connect()
        try await eventually { player.has("projection") }
        let claim = await player.send("select_character", payload: ["character_id": CoopStarterCampaign.hostCharacterID.uuidString])
        try await eventually { player.has("character_selected", request: claim) }
        await network.dropResponses()
        let action = await player.send("submit_action", payload: ["text": "inspect the bell"])
        try await eventually { player.has("error", request: action, field: "code", value: "outcome_unknown") }
        let revision = await runtime.snapshot().revision
        let next = await player.send("submit_action", payload: ["text": "inspect the bell"])
        XCTAssertTrue(player.has("error", request: next, field: "code", value: "reconnect_required"))
        let reconnect = await player.send("reconnect")
        try await eventually { player.has("connection", request: reconnect, field: "phase", value: "reconnected") }
        let restored = await runtime.snapshot()
        XCTAssertEqual(restored.revision, revision + 1) // Readmission updates the peer binding.
        XCTAssertTrue(player.has("dice_outcome", field: "turn_id", value: action.uuidString))
        await player.session.stop(reason: "test")
        try await host.stop()
    }

    private func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw CoopRuntimeError("Expected session event did not arrive.") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    private final class Client {
        let id: UUID
        private let output = Output()
        let session: PlayerSession

        private final class Output { var lines: [String] = [] }

        init(_ network: PlayerLoopback, id: UUID = UUID()) {
            self.id = id
            session = PlayerSession(host: "Test Realm", name: "Player", playerID: id, timeout: .milliseconds(700),
                                    jsonl: true, makeTransport: network.client) { [output] in
                output.lines.append(String(decoding: $0, as: UTF8.self))
            }
        }

        var lines: [String] { output.lines }

        var messages: [[String: Any]] {
            lines.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        }

        var latestRevision: UInt64? {
            let message = messages.last { $0["type"] as? String == "projection" }
            return (message?["payload"] as? [String: Any])?["revision"] as? UInt64
        }

        func send(_ type: String, payload: [String: String] = [:]) async -> UUID {
            let id = UUID()
            guard let bytes = try? PlayerJSON.encode(type, payload, request: id) else {
                XCTFail("Could not encode request")
                return id
            }
            await session.input(String(decoding: bytes, as: UTF8.self))
            return id
        }

        func has(_ type: String, request: UUID? = nil, field: String? = nil, value: String? = nil) -> Bool {
            messages.contains { message in
                guard message["type"] as? String == type else { return false }
                if let request, message["request_id"] as? String != request.uuidString { return false }
                if let field { return (message["payload"] as? [String: Any])?[field] as? String == value }
                return true
            }
        }
    }
}

private actor PlayerLoopback {
    private var endpoints: [CoopPeerID: AsyncStream<CoopTransportEvent>.Continuation] = [:]
    private var suppressResponses = false
    private let replaceHostSessionIDs: Bool

    init(replaceHostSessionIDs: Bool = false) {
        self.replaceHostSessionIDs = replaceHostSessionIDs
    }

    nonisolated func host() -> Endpoint { Endpoint(network: self, peerID: "host") }
    nonisolated func client() -> Endpoint { Endpoint(network: self, peerID: UUID().uuidString) }

    func dropResponses() { suppressResponses = true }

    private func register(_ endpoint: Endpoint) {
        endpoints[endpoint.peerID] = endpoint.output
        if endpoint.peerID != "host", endpoints["host"] != nil {
            endpoint.output.yield(.discovered(peerID: "host", displayName: "Test Realm 123A"))
        }
    }

    private func join(_ peer: CoopPeerID, host: CoopPeerID) {
        endpoints[host]?.yield(.connected(peerID: peer))
        endpoints[peer]?.yield(.connected(peerID: host))
    }

    private func send(_ data: Data, sender: CoopPeerID, recipients: CoopRecipientSet) throws {
        let message = try CoopWireCodec.decode(data).payload
        if suppressResponses, case .hostResponse = message { return }
        guard case .peers(let peers) = recipients else { throw CoopRuntimeError("Expected targeted transport.") }
        let bytes: Data
        if replaceHostSessionIDs, sender == "host" {
            bytes = try CoopWireCodec.encode(CoopWireEnvelope(sessionID: UUID(), senderPeerID: sender, payload: message))
        } else {
            bytes = data
        }
        for peer in peers { endpoints[peer]?.yield(.received(peerID: sender, data: bytes)) }
    }

    private func disconnect(_ peer: CoopPeerID) {
        endpoints.removeValue(forKey: peer)?.finish()
        if peer == "host" {
            for endpoint in endpoints.values { endpoint.yield(.disconnected(peerID: peer)) }
        } else {
            endpoints["host"]?.yield(.disconnected(peerID: peer))
        }
    }

    final class Endpoint: CoopGameTransport {
        let events: AsyncStream<CoopTransportEvent>
        let output: AsyncStream<CoopTransportEvent>.Continuation
        let peerID: CoopPeerID
        private let network: PlayerLoopback

        init(network: PlayerLoopback, peerID: CoopPeerID) {
            self.network = network
            self.peerID = peerID
            (events, output) = AsyncStream.makeStream()
        }

        func startHosting() async throws { await network.register(self) }
        func startBrowsing() async throws { await network.register(self) }
        func invite(peerID: CoopPeerID) async throws { await network.join(self.peerID, host: peerID) }
        func send(_ data: Data, to recipients: CoopRecipientSet, reliability: CoopReliability) async throws {
            try await network.send(data, sender: peerID, recipients: recipients)
        }
        func disconnect() async { await network.disconnect(peerID) }
    }
}
