import Foundation

#if canImport(MultipeerConnectivity)
import MultipeerConnectivity
#endif

public enum CoopReliability: Sendable { case reliable, bestEffort }
public enum CoopRecipientSet: Sendable { case all, peers(Set<CoopPeerID>) }

public struct CoopWireEnvelope<Payload: Codable & Sendable>: Codable, Sendable {
    public let protocolVersion: UInt16
    public let messageID: UUID
    public let sessionID: UUID
    public let senderPeerID: CoopPeerID
    public let sentAt: Date
    public let payload: Payload
    public init(protocolVersion: UInt16 = 1, messageID: UUID = UUID(), sessionID: UUID, senderPeerID: CoopPeerID, sentAt: Date = Date(), payload: Payload) {
        self.protocolVersion = protocolVersion; self.messageID = messageID; self.sessionID = sessionID; self.senderPeerID = senderPeerID; self.sentAt = sentAt; self.payload = payload
    }
}

public enum CoopTransportMessage: Codable, Sendable {
    case joinRequest(displayName: String, playerID: CoopPlayerID, protocolVersion: UInt16)
    case characterClaim(playerID: CoopPlayerID, characterID: CoopCharacterID, commandID: UUID)
    case intent(CoopPlayerIntentSubmission)
    case eventBatch([CommittedCoopEvent])
    case stateProjection(CoopStateProjection)
    case hostResponse(CoopHostResponse)
    case acknowledgement(sequence: UInt64)
    case admissionNotice(reason: String)
    case heartbeat
    case resyncRequest(afterSequence: UInt64)
}

public enum CoopTransportEvent: Sendable {
    case discovered(peerID: CoopPeerID, displayName: String)
    case lost(peerID: CoopPeerID)
    case connected(peerID: CoopPeerID)
    case disconnected(peerID: CoopPeerID)
    case received(peerID: CoopPeerID, data: Data)
    case failed(String)
}

public protocol CoopGameTransport: AnyObject, Sendable {
    var peerID: CoopPeerID { get }
    var events: AsyncStream<CoopTransportEvent> { get }
    func startHosting() async throws
    func startBrowsing() async throws
    func invite(peerID: CoopPeerID) async throws
    func send(_ data: Data, to recipients: CoopRecipientSet, reliability: CoopReliability) async throws
    func stopDiscovery() async
    func disconnect() async
}

public extension CoopGameTransport {
    func stopDiscovery() async {}
}

public enum CoopWireCodec {
    public static func encode(_ envelope: CoopWireEnvelope<CoopTransportMessage>) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(envelope)
    }

    public static func decode(_ data: Data) throws -> CoopWireEnvelope<CoopTransportMessage> {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(CoopWireEnvelope<CoopTransportMessage>.self, from: data)
    }
}

/// In-process transport used by solo mode and protocol tests. It deliberately
/// uses the same bytes and envelope as the nearby transport.
public final class LoopbackCoopTransport: CoopGameTransport, @unchecked Sendable {
    public let peerID: CoopPeerID
    public let events: AsyncStream<CoopTransportEvent>
    private let continuation: AsyncStream<CoopTransportEvent>.Continuation
    private var connected = false

    public init(peerID: CoopPeerID = UUID().uuidString) {
        self.peerID = peerID
        var continuation: AsyncStream<CoopTransportEvent>.Continuation!
        events = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    public func startHosting() async throws { connected = true }
    public func startBrowsing() async throws { connected = true }
    public func invite(peerID: CoopPeerID) async throws { continuation.yield(.connected(peerID: peerID)) }
    public func send(_ data: Data, to recipients: CoopRecipientSet, reliability: CoopReliability) async throws {
        guard connected else { throw CoopRuntimeError("Transport is not connected.") }
        continuation.yield(.received(peerID: peerID, data: data))
    }
    public func disconnect() async { connected = false; continuation.finish() }
}

#if canImport(MultipeerConnectivity)
/// Nearby transport adapter. Discovery metadata contains only a display name
/// and protocol version; campaign state is exchanged only after approval.
public final class MultipeerGameTransport: NSObject, CoopGameTransport, @unchecked Sendable {
    public static let serviceType = "unwritten-realm"
    public let peerID: CoopPeerID
    public let events: AsyncStream<CoopTransportEvent>
    private let continuation: AsyncStream<CoopTransportEvent>.Continuation
    private let peer: MCPeerID
    private let session: MCSession
    private let browser: MCNearbyServiceBrowser
    private let advertiser: MCNearbyServiceAdvertiser
    private let peersLock = NSLock()
    private var peerIDs: [MCPeerID: CoopPeerID] = [:]
    private var discovered: [CoopPeerID: MCPeerID] = [:]

    private func id(for peer: MCPeerID) -> CoopPeerID {
        peersLock.withLock {
            if let id = peerIDs[peer] { return id }
            let id = UUID().uuidString
            peerIDs[peer] = id
            return id
        }
    }

    public init(displayName: String, peerID: CoopPeerID = UUID().uuidString) {
        self.peerID = peerID; self.peer = MCPeerID(displayName: displayName)
        self.session = MCSession(peer: self.peer, securityIdentity: nil, encryptionPreference: .required)
        self.browser = MCNearbyServiceBrowser(peer: self.peer, serviceType: Self.serviceType)
        self.advertiser = MCNearbyServiceAdvertiser(peer: self.peer, discoveryInfo: ["v": "1"], serviceType: Self.serviceType)
        var continuation: AsyncStream<CoopTransportEvent>.Continuation!
        events = AsyncStream { continuation = $0 }; self.continuation = continuation
        super.init()
        session.delegate = self; browser.delegate = self; advertiser.delegate = self
    }

    public func startHosting() async throws { advertiser.startAdvertisingPeer() }
    public func startBrowsing() async throws { browser.startBrowsingForPeers() }
    public func invite(peerID: CoopPeerID) async throws {
        guard let target = peersLock.withLock({ discovered[peerID] }) else { throw CoopRuntimeError("Peer is not available.") }
        browser.invitePeer(target, to: session, withContext: nil, timeout: 15)
    }
    public func send(_ data: Data, to recipients: CoopRecipientSet, reliability: CoopReliability) async throws {
        let peers: [MCPeerID]
        switch recipients { case .all: peers = session.connectedPeers; case .peers(let ids): peers = session.connectedPeers.filter { ids.contains(id(for: $0)) } }
        guard !peers.isEmpty else { return }
        try session.send(data, toPeers: peers, with: reliability == .reliable ? .reliable : .unreliable)
    }
    public func stopDiscovery() async {
        browser.stopBrowsingForPeers()
        advertiser.stopAdvertisingPeer()
    }

    public func disconnect() async {
        await stopDiscovery()
        session.disconnect()
        continuation.finish()
    }
}

extension MultipeerGameTransport: MCSessionDelegate, MCNearbyServiceBrowserDelegate, MCNearbyServiceAdvertiserDelegate {
    public func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        switch state { case .connected: continuation.yield(.connected(peerID: id(for: peerID))); case .notConnected: continuation.yield(.disconnected(peerID: id(for: peerID))); default: break }
    }
    public func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) { continuation.yield(.received(peerID: id(for: peerID), data: data)) }
    public func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    public func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    public func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
    public func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String : String]?) {
        let id = id(for: peerID)
        peersLock.withLock { discovered[id] = peerID }
        continuation.yield(.discovered(peerID: id, displayName: peerID.displayName))
    }

    public func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        let id = id(for: peerID)
        _ = peersLock.withLock { discovered.removeValue(forKey: id) }
        continuation.yield(.lost(peerID: id))
    }

    public func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) { continuation.yield(.failed(error.localizedDescription)) }
    public func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) { invitationHandler(true, session) }
    public func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) { continuation.yield(.failed(error.localizedDescription)) }
}
#endif
