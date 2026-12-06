import Darwin
import Foundation
import Network

// Discovery stays available when a Watch is already paired.
final class PairingServer {
    private let name: String
    private let port: NWEndpoint.Port
    private let discoveryID = UUID()
    private var lanListener: NWListener?
    private var datagrams: [ObjectIdentifier: NWConnection] = [:]
    private var discoveryListener: NWListener?
    private var manualListener: NWListener?
    private var sessions: [UUID: PairingSession] = [:]
    private var selected: UUID?

    var onRequest: ((PairingSession.Request?) -> Void)?
    var onComplete: ((PairingKey, PairingSession.Request) -> Void)?
    var onAvailability: ((Bool) -> Void)?

    init(name: String, port: NWEndpoint.Port = LocalPairing.port) {
        self.name = name
        self.port = port
    }

    var directPort: NWEndpoint.Port? { manualListener?.port }

    func start() {
        if manualListener == nil { startListener(mode: .manual) }
        if discoveryListener == nil { startListener(mode: .discovery) }
    }

    private func startListener(mode: PairingMode) {
        do {
            let listener = try NWListener(using: .tcp, on: mode == .manual ? port : .any)
            if mode == .discovery {
                discoveryListener = listener
                listener.service = .init(name: name, type: LocalPairing.serviceType,
                                         txtRecord: NWTXTRecord([
                                            LanDiscovery.identifierKey: discoveryID.uuidString,
                                            LanDiscovery.addressesKey: Self.addresses().prefix(6).joined(separator: ",")
                                         ]))
            } else {
                manualListener = listener
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.isCurrent(listener, mode: mode) else { return }
                switch state {
                case .ready:
                    if mode == .manual { self.startLANListener() }
                    self.onAvailability?(true)
                case .waiting, .failed:
                    listener.cancel()
                    if mode == .discovery {
                        self.discoveryListener = nil
                    } else {
                        self.manualListener = nil
                        self.stopLANListener()
                    }
                    self.onAvailability?(self.discoveryListener != nil || self.manualListener != nil)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self, let listener, self.isCurrent(listener, mode: mode) else { connection.cancel(); return }
                self.accept(connection, mode: mode)
            }
            listener.start(queue: .main)
        } catch {
            onAvailability?(discoveryListener != nil || manualListener != nil)
        }
    }

    private func startLANListener() {
        guard lanListener == nil, let directPort else { return }
        let parameters = NWParameters.udp
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        guard let listener = try? NWListener(using: parameters, on: directPort) else { return }
        lanListener = listener
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener, self.lanListener === listener else { connection.cancel(); return }
            self.answerDiscovery(connection)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.lanListener === listener else { return }
            switch state {
            case .waiting, .failed: self.stopLANListener()
            default: break
            }
        }
        listener.start(queue: .main)
    }

    private func answerDiscovery(_ connection: NWConnection) {
        guard datagrams.count < 12,
              case .hostPort(.ipv4(let address), _) = connection.endpoint else { connection.cancel(); return }
        let client = address.rawValue.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard LanInterface.active().contains(where: { $0.address & $0.mask == client & $0.mask }) else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        datagrams[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.datagrams[id] === connection else { return }
            guard case .ready = state else {
                if case .failed = state { self.endDatagram(id) }
                return
            }
            connection.stateUpdateHandler = nil
            connection.receiveMessage { [weak self, weak connection] data, _, _, _ in
                guard let self, let connection, self.datagrams[id] === connection else { return }
                guard let data, let response = LanDiscovery.response(for: data, id: self.discoveryID, name: self.name) else {
                    self.endDatagram(id)
                    return
                }
                connection.send(content: response, completion: .contentProcessed { [weak self] _ in self?.endDatagram(id) })
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.endDatagram(id) }
    }

    private func endDatagram(_ id: ObjectIdentifier) {
        datagrams.removeValue(forKey: id)?.cancel()
    }

    private func stopLANListener() {
        lanListener?.cancel()
        lanListener = nil
        for connection in datagrams.values { connection.cancel() }
        datagrams.removeAll()
    }

    private func isCurrent(_ listener: NWListener, mode: PairingMode) -> Bool {
        listener === (mode == .manual ? manualListener : discoveryListener)
    }

    func approve() {
        guard let selected else { return }
        sessions[selected]?.approve()
    }

    func decline() {
        guard let selected else { return }
        sessions[selected]?.cancel()
        end(selected)
    }

    func stop() {
        stopLANListener()
        discoveryListener?.cancel()
        discoveryListener = nil
        manualListener?.cancel()
        manualListener = nil
        for session in sessions.values { session.cancel() }
        sessions.removeAll()
        selected = nil
        onRequest?(nil)
    }

    private func accept(_ connection: NWConnection, mode: PairingMode) {
        guard selected == nil, sessions.count < 4 else { connection.cancel(); return }
        let id = UUID()
        let session = PairingSession(connection: connection, name: name, role: .mac, mode: mode,
                                     allowsLANDiscovery: mode == .manual)
        sessions[id] = session
        session.onRequest = { [weak self] request in
            guard let self else { return }
            guard self.selected == nil else {
                self.sessions[id]?.cancel()
                self.end(id)
                return
            }
            self.selected = id
            self.onRequest?(request)
        }
        session.onComplete = { [weak self] key, request in
            guard let self, self.selected == id else { return }
            self.sessions.removeValue(forKey: id)
            self.end(id)
            self.onComplete?(key, request)
        }
        session.onEnd = { [weak self] in self?.end(id) }
        session.start()
    }

    private func end(_ id: UUID) {
        sessions.removeValue(forKey: id)
        guard selected == id else { return }
        selected = nil
        onRequest?(nil)
    }

    static func addresses() -> [String] {
        Array(Set(LanInterface.active().map(\.host))).sorted()
    }
}
