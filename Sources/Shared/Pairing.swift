import CryptoKit
import Foundation
import Network

enum PairingMode: UInt8 {
    case discovery = 1, manual
}

enum LocalPairing {
    static let serviceType = "_wristmic-pair._tcp"
    static let port: NWEndpoint.Port = 49173
    static let lifetime: TimeInterval = 120

    static func address(_ text: String) -> String? {
        let fields = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 4, fields.allSatisfy({ (1...3).contains($0.count) && $0.utf8.allSatisfy { (48...57).contains($0) } }) else {
            return nil
        }
        let bytes = fields.compactMap { UInt8($0) }
        guard bytes.count == 4, let first = bytes.first, first > 0, first != 127, first < 224 else { return nil }
        return bytes.map(String.init).joined(separator: ".")
    }

    static func pin(_ text: String) -> String? {
        let pin = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return pin.utf8.count == 4 && pin.utf8.allSatisfy { (48...57).contains($0) } ? pin : nil
    }
}

// A short authentication string is derived after the initiator commits to its
// ephemeral key. The PIN is checked locally and never sent across the network.
final class PairingSession {
    enum Role: String { case watch, mac }

    struct Request {
        let name: String
        let mode: PairingMode
        let pin: String?
    }

    private enum Step { case offer, answer, reveal, approval, finished }

    private let link: Link
    private let role: Role
    private let privateKey = Curve25519.KeyAgreement.PrivateKey()
    private let name: Data
    private var mode: PairingMode
    private let allowsLANDiscovery: Bool
    private var step: Step
    private var offer = Data()
    private var answer = Data()
    private var key: SymmetricKey?
    private var approvalKey: SymmetricKey?
    private var peer: Request?
    private var hasApproved = false
    private var didSendApproval = false
    private var peerApproved = false
    private var expiry: DispatchWorkItem?

    var onRequest: ((Request) -> Void)?
    var onPeerApproval: (() -> Void)?
    var onTransportReady: (() -> Void)?
    var onTransportIssue: ((NWError) -> Void)?
    var onComplete: ((PairingKey, Request) -> Void)?
    var onEnd: (() -> Void)?

    init(connection: NWConnection, name: String, role: Role, mode: PairingMode = .discovery,
         allowsLANDiscovery: Bool = false) {
        link = Link(connection, waitForInitialConnectivity: true)
        self.role = role
        self.name = LinkText.encoded(name)
        self.mode = mode
        self.allowsLANDiscovery = allowsLANDiscovery
        step = role == .mac ? .offer : .answer
    }

    private lazy var localPayload: Data = {
        let nonce = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        return privateKey.publicKey.rawRepresentation + nonce + name
    }()

    func start() {
        let expiry = DispatchWorkItem { [weak self] in self?.fail() }
        self.expiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + LocalPairing.lifetime, execute: expiry)
        link.onReady = { [weak self] in
            guard let self else { return }
            self.onTransportReady?()
            guard self.role == .watch else { return }
            self.offer = Data([self.mode.rawValue]) + Self.commit(self.localPayload, mode: self.mode)
            self.link.send(.pairOffer, body: self.offer)
        }
        link.onWaiting = { [weak self] error in self?.onTransportIssue?(error) }
        link.onFrame = { [weak self] in self?.receive($0) }
        link.onEnd = { [weak self] error in
            if let error { self?.onTransportIssue?(error) }
            self?.fail()
        }
        link.start()
    }

    func approve() {
        guard step == .approval, !hasApproved, let approvalKey else { return }
        hasApproved = true
        link.send(.pairApprove, body: Self.proof(for: role, key: approvalKey)) { [weak self] in
            self?.didSendApproval = true
            self?.completeIfReady()
        }
    }

    func cancel() {
        step = .finished
        expiry?.cancel()
        link.cancel()
    }

    private func fail() {
        guard step != .finished else { return }
        cancel()
        onEnd?()
    }

    private func receive(_ frame: AudioWire.Frame) {
        switch (step, frame.kind) {
        case (.offer, .pairOffer):
            guard let offeredMode = PairingMode(rawValue: frame.body[0]),
                  offeredMode == mode || (allowsLANDiscovery && offeredMode == .discovery) else {
                fail()
                return
            }
            mode = offeredMode
            offer = frame.body
            answer = localPayload
            step = .reveal
            link.send(.pairAnswer, body: answer)
        case (.answer, .pairAnswer):
            answer = frame.body
            guard prepare(peerPayload: answer, reveal: localPayload) else { fail(); return }
            link.send(.pairReveal, body: localPayload)
            if let peer { onRequest?(peer) }
        case (.reveal, .pairReveal):
            guard Data(offer.dropFirst()) == Self.commit(frame.body, mode: mode),
                  prepare(peerPayload: frame.body, reveal: frame.body) else { fail(); return }
            if let peer { onRequest?(peer) }
        case (.approval, .pairApprove):
            guard let approvalKey, !peerApproved,
                  HMAC<SHA256>.isValidAuthenticationCode(frame.body,
                      authenticating: Self.approvalMessage(for: role == .watch ? .mac : .watch), using: approvalKey) else {
                fail()
                return
            }
            peerApproved = true
            onPeerApproval?()
            completeIfReady()
        default:
            fail()
        }
    }

    private func prepare(peerPayload: Data, reveal: Data) -> Bool {
        guard let peerName = LinkText.decoded(Data(peerPayload.dropFirst(48))),
              let publicKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPayload.prefix(32)),
              let shared = try? privateKey.sharedSecretFromKeyAgreement(with: publicKey) else { return false }
        let salt = Data(SHA256.hash(data: Data("WristMic pairing v2".utf8) +
            Data(SHA256.hash(data: offer)) + Data(SHA256.hash(data: answer)) + Data(SHA256.hash(data: reveal))))
        func derive(_ purpose: String) -> SymmetricKey {
            shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: Data(purpose.utf8), outputByteCount: 32)
        }
        key = derive("audio identity")
        approvalKey = derive("approval")
        var pin: String?
        if mode == .manual {
            let value = derive("manual comparison").withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self)) }
            pin = String(format: "%04d", Int(value % 10_000))
        }
        peer = Request(name: peerName, mode: mode, pin: pin)
        step = .approval
        return true
    }

    private func completeIfReady() {
        guard step == .approval, didSendApproval, peerApproved, let key, let peer else { return }
        step = .finished
        expiry?.cancel()
        onComplete?(PairingKey(key), peer)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in link.cancel() }
    }

    private static func commit(_ data: Data, mode: PairingMode) -> Data {
        Data(SHA256.hash(data: Data("WristMic commitment v2".utf8) + Data([mode.rawValue]) + data))
    }

    private static func approvalMessage(for role: Role) -> Data {
        Data(("WristMic approval v2 " + role.rawValue).utf8)
    }

    private static func proof(for role: Role, key: SymmetricKey) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: approvalMessage(for: role), using: key))
    }
}
