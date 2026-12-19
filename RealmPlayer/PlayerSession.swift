import Foundation

@MainActor
final class PlayerSession {
    private struct Connection: Encodable { let phase: String }
    private struct Admission: Encodable {
        let status: String
        let reason: String?
    }
    private struct Failure: Encodable {
        let code: String
        let message: String
    }
    private struct Disconnect: Encodable { let reason: String }

    private enum Mutation {
        case claim(UUID)
        case action(String)
    }

    let finished: AsyncStream<Void>
    private let completion: AsyncStream<Void>.Continuation
    private let host: String
    private let name: String
    private let playerID: UUID
    private let timeout: Duration
    private let jsonl: Bool
    private let makeTransport: () -> any CoopGameTransport
    private let write: (Data) -> Void

    private var remote: CoopRemoteSession?
    private var listening: Task<Void, Never>?
    private var connecting: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var requestDeadline: Task<Void, Never>?
    private var reconnectRequest: UUID?
    private var pending: (id: UUID, operation: Mutation)?
    private var requiresReconnect = false
    private var campaignID: UUID?
    private var projection: PlayerProjectionView?
    private var seenEvents = Set<UUID>()
    private var stopping = false
    private(set) var exitCode: Int32 = 0

    init(host: String, name: String, playerID: UUID, timeout: Duration, jsonl: Bool,
         makeTransport: @escaping () -> any CoopGameTransport, write: @escaping (Data) -> Void) {
        self.host = host
        self.name = name
        self.playerID = playerID
        self.timeout = timeout
        self.jsonl = jsonl
        self.makeTransport = makeTransport
        self.write = write
        (finished, completion) = AsyncStream.makeStream()
    }

    static func chooseHost(_ name: String, from peers: [CoopPeerID: String]) throws -> CoopPeerID {
        let exact = peers.filter { $0.value == name }
        let matches = exact.isEmpty ? peers.filter {
            $0.value.hasPrefix(name + " ") &&
            $0.value.dropFirst(name.count + 1).count == 4 &&
            $0.value.dropFirst(name.count + 1).allSatisfy { $0.isASCII && $0.isHexDigit }
        } : exact
        guard matches.count == 1, let peer = matches.keys.first else {
            if matches.isEmpty { throw CoopRuntimeError("Host \(name) was not discovered.") }
            throw CoopRuntimeError("Multiple hosts match \(name). Use a full advertised name: \(matches.values.sorted().joined(separator: ", ")).")
        }
        return peer
    }

    func connect(request: UUID? = nil) async {
        guard !stopping else { return }
        connecting?.cancel()
        listening?.cancel()
        deadline?.cancel()
        let old = remote
        let session = CoopRemoteSession(transport: makeTransport(), playerID: playerID, displayName: name)
        remote = session
        projection = nil
        reconnectRequest = request
        emit("connection", Connection(phase: request == nil ? "discovering" : "reconnecting"),
             human: "Looking for \(host)…")
        connecting = Task {
            await old?.stop()
            guard remote === session, !Task.isCancelled else { return }
            do {
                try await session.browse()
                try await Task.sleep(for: min(timeout / 2, .seconds(5)))
                guard remote === session else { return }
                let peer = try Self.chooseHost(host, from: session.peers)
                emit("connection", Connection(phase: "connecting"), human: "Connecting to \(session.peers[peer] ?? host)…")
                try await session.invite(peer)
            } catch is CancellationError {
                return
            } catch {
                guard remote === session else { return }
                await connectionFailed("connection_failed", error.localizedDescription)
            }
        }
        listening = Task {
            for await event in session.events {
                guard remote === session, !Task.isCancelled else { return }
                await handle(event)
            }
        }
        deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            guard remote === session, projection == nil else { return }
            await connectionFailed("connection_timeout", "Timed out waiting for the host. Check the host's admission queue.")
        }
    }

    func input(_ line: String) async {
        guard !stopping else { return }
        if jsonl {
            do {
                let request = try PlayerRequest.decode(line)
                guard request.version == 1 else {
                    fail("unsupported_version", "Use JSONL version 1.", request: request.requestID)
                    return
                }
                await dispatch(request.type, id: request.requestID, character: request.payload.characterID, text: request.payload.text)
            } catch {
                fail("invalid_request", "Expected a versioned JSONL request with a UUID request_id and object payload.",
                     request: PlayerRequest.correlationID(line))
            }
        } else {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return }
            let args = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            switch args[0] {
            case "/help":
                writeLine("/status  /characters  /select UUID  /reconnect  /quit\nEnter an action in natural language to play.")
            case "/status": await dispatch("status", id: UUID())
            case "/characters":
                showCharacters(projection?.characters ?? [])
            case "/select":
                await dispatch("select_character", id: UUID(), character: args.dropFirst().first.flatMap { UUID(uuidString: String($0)) })
            case "/reconnect": await dispatch("reconnect", id: UUID())
            case "/quit": await dispatch("quit", id: UUID())
            default:
                if trimmed.hasPrefix("/") { fail("unknown_command", "Use /help for commands.") }
                else { await dispatch("submit_action", id: UUID(), text: trimmed) }
            }
        }
    }

    func stop(reason: String, request: UUID? = nil) async {
        guard !stopping else { return }
        stopping = true
        if let reconnect = reconnectRequest { fail("cancelled", "Reconnect was cancelled.", request: reconnect) }
        if let pending { fail("outcome_unknown", "The request was interrupted. Its outcome is unknown.", request: pending.id) }
        await closeConnection()
        emit("disconnected", Disconnect(reason: reason), request: request, human: "Disconnected.")
        completion.finish()
    }

    private func dispatch(_ type: String, id: UUID, character: UUID? = nil, text: String? = nil) async {
        if pending?.id == id || reconnectRequest == id {
            fail("duplicate_request", "That request ID is already in flight.")
            return
        }
        switch type {
        case "select_character":
            guard let character else { fail("invalid_request", "Supply a character_id UUID.", request: id); return }
            await mutate(.claim(character), id: id)
        case "submit_action":
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 2000 else {
                fail("invalid_request", "Supply an action of 1 to 2,000 UTF-8 bytes.", request: id)
                return
            }
            await mutate(.action(text), id: id)
        case "status":
            if let projection { showProjection(projection, request: id) }
            else {
                let phase = remote == nil ? "disconnected" : (reconnectRequest == nil ? "joining" : "reconnecting")
                emit("connection", Connection(phase: phase), request: id, human: "Connection: \(phase)")
            }
        case "reconnect":
            guard pending == nil, remote == nil || projection != nil else {
                fail("busy", "Wait for the current operation before reconnecting.", request: id)
                return
            }
            await connect(request: id)
        case "quit": await stop(reason: "quit", request: id)
        default: fail("unknown_command", "Unknown request type \(type).", request: id)
        }
    }

    private func mutate(_ operation: Mutation, id: UUID) async {
        guard let remote, let projection else {
            fail("not_admitted", "Wait for admission before sending gameplay requests.", request: id)
            return
        }
        guard !requiresReconnect else { fail("reconnect_required", "Reconnect before sending another action.", request: id); return }
        guard pending == nil else { fail("busy", "Wait for the current gameplay request.", request: id); return }
        switch operation {
        case .action where projection.characterID == nil:
            fail("character_required", "Select a character before acting.", request: id)
            return
        case .claim where projection.characterID != nil:
            fail("character_assigned", "You already have a character.", request: id)
            return
        default: break
        }

        pending = (id, operation)
        requestDeadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            guard pending?.id == id else { return }
            requiresReconnect = true
            finishMutation()
            fail("outcome_unknown", "The host did not confirm the request. Reconnect to refresh the campaign.", request: id)
        }
        do {
            switch operation {
            case .claim(let character): try await remote.claim(character, commandID: id)
            case .action(let text): try await remote.submit(text, commandID: id)
            }
        } catch {
            guard pending?.id == id else { return }
            finishMutation()
            requiresReconnect = true
            fail("outcome_unknown", error.localizedDescription, request: id)
        }
    }

    private func finishMutation() {
        requestDeadline?.cancel()
        pending = nil
    }

    private func handle(_ event: CoopRemoteSession.Event) async {
        switch event {
        case .discoveryChanged: break
        case .awaitingAdmission:
            emit("admission", Admission(status: "pending", reason: nil), human: "Waiting for the host to approve \(name)…")
        case .projection(let update):
            if let campaignID, campaignID != update.campaignID {
                await connectionFailed("campaign_changed", "The selected host is running a different campaign.")
                return
            }
            let view = PlayerProjectionView(update, playerID: playerID)
            if projection == nil {
                campaignID = update.campaignID
                deadline?.cancel()
                requiresReconnect = false
                emit("admission", Admission(status: "approved", reason: nil), human: "Admission approved.")
            }
            projection = view
            showProjection(view)
            showCharacters(view.characters)
            showStory(update.visibleEvents)
            if let request = reconnectRequest {
                reconnectRequest = nil
                emit("connection", Connection(phase: "reconnected"), request: request, human: "Reconnected.")
            }
            if let pending, case .claim(let character) = pending.operation,
               view.characterID == character,
               let claim = update.visibleEvents.first(where: { event in
                   guard event.causedBy == pending.id, case .characterClaimed(let owner, let claimed) = event.payload else { return false }
                   return owner == playerID && claimed == character
               }) {
                finishMutation()
                emit("character_selected", PlayerSelection(characterID: character, sequence: claim.sequence),
                     request: pending.id, human: "Character selected.")
            }
        case .response(let response):
            guard let projection, response.projection.campaignID == campaignID else { return }
            let events = response.events.filter { $0.audience.includes(playerID) }
            showStory(events)
            guard let pending else { return }
            if !response.accepted {
                finishMutation()
                fail("host_rejected", response.reason ?? "The host rejected the request.", request: pending.id)
            } else if case .action = pending.operation {
                let committed = events.filter { $0.causedBy == pending.id }.sorted { $0.sequence < $1.sequence }
                guard let first = committed.first, let last = committed.last, let turn = first.causedBy else { return }
                finishMutation()
                emit("turn_resolved", PlayerTurn(turnID: turn, firstSequence: first.sequence, lastSequence: last.sequence,
                                                revision: projection.revision, duplicate: response.duplicate),
                     request: pending.id, human: "Turn resolved.")
            }
        case .admissionNotice(let reason):
            emit("admission", Admission(status: projection == nil ? "denied" : "revoked", reason: reason), human: reason)
            await connectionFailed("admission_ended", reason)
        case .disconnected:
            await connectionFailed("connection_lost", "The host disconnected.")
        case .failure(let reason):
            await connectionFailed("transport_failed", reason)
        }
    }

    private func closeConnection() async {
        let old = remote
        remote = nil
        projection = nil
        connecting?.cancel()
        listening?.cancel()
        deadline?.cancel()
        finishMutation()
        await old?.stop()
    }

    private func connectionFailed(_ code: String, _ reason: String) async {
        let wasAdmitted = projection != nil
        let request = reconnectRequest
        reconnectRequest = nil
        if let pending { fail("outcome_unknown", "The connection ended before confirmation.", request: pending.id) }
        fail(code, reason, request: request)
        if !wasAdmitted, campaignID == nil, request == nil {
            exitCode = 1
            await stop(reason: code)
        } else {
            emit("disconnected", Disconnect(reason: code), human: "Disconnected. Use /reconnect to try again.")
            await closeConnection()
        }
    }

    private func showProjection(_ view: PlayerProjectionView, request: UUID? = nil) {
        if jsonl {
            emit("projection", view, request: request)
            return
        }
        if let location = view.location {
            writeLine("\n\(location.name) · \(view.phase) · revision \(view.revision)")
            if request != nil || lastLocation != location.id {
                writeLine(location.description)
                if !location.landmarks.isEmpty { writeLine("Landmarks: \(location.landmarks.joined(separator: ", "))") }
                lastLocation = location.id
            }
            if !location.paths.isEmpty {
                writeLine("Paths: \(location.paths.map(\.name).joined(separator: ", "))")
                writeLine("To travel, name one of these paths in your action.")
            }
        }
        if let character = view.characters.first(where: { $0.id == view.characterID }) {
            writeLine("\(character.name) · health \(character.health)/\(character.maxHealth)")
            writeLine("Inventory: \(character.inventory.isEmpty ? "empty" : character.inventory.joined(separator: ", "))")
        }
        if let active = view.activeActorID, let actor = view.actors.first(where: { $0.id == active }) {
            writeLine("Round \(view.round ?? 1) · \(actor.name)'s turn")
        }
        if !view.actors.isEmpty {
            writeLine("Nearby: \(view.actors.map { "\($0.name) (\($0.zone), \($0.health)/\($0.maxHealth) health)" }.joined(separator: ", "))")
        }
        if !view.facts.isEmpty { writeLine(view.facts.joined(separator: "\n")) }
    }

    private var lastLocation: String?

    private func showCharacters(_ characters: [PlayerCharacterView]) {
        if jsonl { emit("characters", characters); return }
        writeLine("Characters:")
        for character in characters {
            let status = character.ownerID == nil ? "available" : (character.ownerID == playerID ? "yours" : "claimed")
            writeLine("  \(character.name) · \(status) · \(character.id)")
        }
        if projection?.characterID == nil, characters.contains(where: { $0.ownerID == nil }) {
            writeLine("Choose a character with /select UUID.")
        }
    }

    private func showStory(_ events: [CommittedCoopEvent]) {
        for event in events.sorted(by: { $0.sequence < $1.sequence }) {
            guard event.audience.includes(playerID), let story = PlayerStory(event), seenEvents.insert(event.id).inserted else { continue }
            if let text = story.text {
                emit("narration", story, human: text)
            } else if let dice = story.dice, let total = story.total {
                emit("dice_outcome", story, human: "\(story.reason ?? "Roll"): \(dice) + \(story.modifier ?? 0) = \(total)")
            }
        }
    }

    private func writeLine(_ text: String) {
        write(Data((text + "\n").utf8))
    }

    private func fail(_ code: String, _ message: String, request: UUID? = nil) {
        emit("error", Failure(code: code, message: message), request: request, human: message)
    }

    private func emit(_ type: String, _ payload: some Encodable, request: UUID? = nil, human: String = "") {
        if jsonl {
            do { write(try PlayerJSON.encode(type, payload, request: request)) }
            catch {
                FileHandle.standardError.write(Data("JSONL encoding failed: \(error.localizedDescription)\n".utf8))
            }
        } else if !human.isEmpty { writeLine(human) }
    }
}
