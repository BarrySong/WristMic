import Foundation
import Network

// The listener, clients, and timer all use the main queue.
final class Receiver {
    enum State: Equatable {
        case unpaired, starting, waiting, connected(String), streaming(String), disconnected, failed
    }

    private var listener: NWListener?
    private var directListener: NWListener?
    private var directReady = false
    private var lastDirectAttempt: UInt64 = 0
    private var clients: [UUID: Peer] = [:]
    private var active: UUID?
    private var code: PairingKey?
    private var timer: Timer?
    private var lastAttempt: UInt64 = 0
    private var driverAvailable = false

    private let name: String
    private let directPort: NWEndpoint.Port
    private let onState: (State) -> Void
    private let onAudio: (Data) -> Void
    private let onClear: () -> Void

    init(name: String, directPort: NWEndpoint.Port = AudioWire.directPort,
         onState: @escaping (State) -> Void, onAudio: @escaping (Data) -> Void, onClear: @escaping () -> Void) {
        self.name = name
        self.directPort = directPort
        self.onState = onState
        self.onAudio = onAudio
        self.onClear = onClear
    }

    var listeningDirectPort: NWEndpoint.Port? { directListener?.port }

    func configure(_ code: PairingKey?) {
        stop()
        self.code = code
        guard let code else {
            onState(.unpaired)
            return
        }
        startListener(code)
        if code.supportsDirectConnection { startDirectListener(code) }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        listener?.cancel()
        listener = nil
        directListener?.cancel()
        directListener = nil
        directReady = false
        for peer in clients.values { peer.link.cancel() }
        clients.removeAll()
        active = nil
        onClear()
    }

    func setDriverAvailable(_ available: Bool) {
        guard driverAvailable != available else { return }
        driverAvailable = available
        if let active, let peer = clients[active] {
            peer.link.send(available ? .inputReady : .unavailable)
        }
    }

    private func startListener(_ code: PairingKey) {
        lastAttempt = DispatchTime.now().uptimeNanoseconds
        if active == nil, !directReady { onState(.starting) }
        do {
            let listener = try NWListener(using: code.parameters())
            self.listener = listener
            listener.service = .init(name: code.serviceName, type: AudioWire.serviceType)
            listener.serviceRegistrationUpdateHandler = { [weak self, weak listener] change in
                guard let self, let listener, self.listener === listener else { return }
                if case .add(let endpoint) = change,
                   case .service(let name, _, _, _) = endpoint, name != code.serviceName {
                    self.listenerFailed()
                }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready:
                    if self.active == nil { self.onState(.waiting) }
                case .waiting, .failed:
                    self.listenerFailed()
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self, let listener, self.listener === listener else { connection.cancel(); return }
                self.accept(connection)
            }
            listener.start(queue: .main)
        } catch {
            listenerFailed()
        }
    }

    private func listenerFailed() {
        listener?.cancel()
        listener = nil
        if active == nil, !directReady { onState(.failed) }
    }

    private func startDirectListener(_ code: PairingKey) {
        lastDirectAttempt = DispatchTime.now().uptimeNanoseconds
        guard let listener = try? NWListener(using: code.parameters(), on: directPort) else { return }
        directListener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.directListener === listener else { return }
            switch state {
            case .ready:
                self.directReady = true
                if self.active == nil { self.onState(.waiting) }
            case .waiting, .failed:
                listener.cancel()
                self.directListener = nil
                self.directReady = false
                if self.active == nil, self.listener == nil { self.onState(.failed) }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener, self.directListener === listener else { connection.cancel(); return }
            self.accept(connection)
        }
        listener.start(queue: .main)
    }

    private func accept(_ connection: NWConnection) {
        guard clients.count < 5 else { connection.cancel(); return }
        let id = UUID()
        let link = Link(connection)
        clients[id] = Peer(link: link)
        link.onFrame = { [weak self] frame in self?.receive(frame, from: id) }
        link.onEnd = { [weak self] _ in self?.close(id, clean: false) }
        link.start()
    }

    private func receive(_ frame: AudioWire.Frame, from id: UUID) {
        guard let peer = clients[id] else { return }
        let time = DispatchTime.now().uptimeNanoseconds
        peer.lastMessage = time
        if active != id {
            guard frame.kind == .hello, let watchName = LinkText.decoded(frame.body) else {
                close(id, clean: false)
                return
            }
            if let active { close(active, clean: false, report: false) }
            active = id
            peer.lastAudio = time
            peer.name = watchName
            peer.link.send(.welcome, body: LinkText.encoded(name))
            if !driverAvailable { peer.link.send(.unavailable) }
            onState(.connected(watchName))
            return
        }
        switch frame.kind {
        case .audio:
            peer.lastAudio = time
            if !peer.hasAudio || peer.starved {
                peer.hasAudio = true
                peer.starved = false
                onState(.streaming(peer.name))
            }
            onAudio(frame.body)
        case .ping:
            peer.link.send(.pong)
        case .stop:
            close(id, clean: true)
        default:
            close(id, clean: false)
        }
    }

    private func close(_ id: UUID, clean: Bool, report: Bool = true) {
        clients.removeValue(forKey: id)?.link.cancel()
        guard active == id else { return }
        active = nil
        onClear()
        if report { onState(clean ? .waiting : .disconnected) }
    }

    private func tick() {
        let time = DispatchTime.now().uptimeNanoseconds
        for id in Array(clients.keys) {
            guard let peer = clients[id] else { continue }
            if time - peer.lastMessage >= 5_000_000_000 {
                close(id, clean: false)
            } else if active == id, !peer.starved, time - peer.lastAudio >= 2_000_000_000 {
                peer.starved = true
                onClear()
                onState(.disconnected)
            }
        }
        if let code {
            if listener == nil, time - lastAttempt >= 4_000_000_000 { startListener(code) }
            if code.supportsDirectConnection, directListener == nil, time - lastDirectAttempt >= 4_000_000_000 {
                startDirectListener(code)
            }
        }
    }

    private final class Peer {
        let link: Link
        var lastMessage = DispatchTime.now().uptimeNanoseconds
        var lastAudio: UInt64 = 0
        var name = "Apple Watch"
        var starved = false
        var hasAudio = false

        init(link: Link) { self.link = link }
    }
}
