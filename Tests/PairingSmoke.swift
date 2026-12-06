import Foundation
import Network

@main
struct PairingSmoke {
    static func main() throws {
        precondition(LocalPairing.address(" 192.168.1.025 ") == "192.168.1.25")
        precondition(LocalPairing.address("192.168..25") == nil)
        precondition(LocalPairing.address("127.0.0.1") == nil)
        precondition(LocalPairing.pin("0007") == "0007" && LocalPairing.pin("１２３４") == nil)
        let trial = Trial()
        try trial.start(.discovery)
        withExtendedLifetime(trial) { dispatchMain() }
    }
}

private final class Trial {
    var mac: PairingSession?
    var watch: PairingSession?
    var browser: NWBrowser?
    var listener: NWListener?
    var mode: PairingMode = .discovery
    var macRequest: PairingSession.Request?
    var watchRequest: PairingSession.Request?
    var keys: [PairingKey] = []
    var connectionStarted = false
    let service = "WristMic smoke " + UUID().uuidString.prefix(8)

    func start(_ mode: PairingMode) throws {
        self.mode = mode
        macRequest = nil
        watchRequest = nil
        keys = []
        connectionStarted = false
        let listener = try NWListener(using: .tcp)
        self.listener = listener
        if mode == .discovery { listener.service = .init(name: String(service), type: LocalPairing.serviceType) }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            let mac = PairingSession(connection: connection, name: "Test Mac", role: .mac, mode: mode)
            self.mac = mac
            mac.onRequest = { [weak self] request in
                self?.macRequest = request
                if mode == .manual { self?.approveManualIfReady() }
            }
            if mode == .discovery {
                mac.onPeerApproval = { [weak self, weak mac] in
                    guard let self else { return }
                    self.validateRequests()
                    precondition(self.keys.isEmpty, "Selecting the Mac must still wait for Mac approval")
                    mac?.approve()
                }
            }
            mac.onComplete = { [weak self] key, _ in self?.done(key) }
            mac.start()
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, case .ready = state, !self.connectionStarted else { return }
            if mode == .manual, let port = listener.port {
                self.connect(.hostPort(host: "127.0.0.1", port: port))
            } else {
                self.browse()
            }
        }
        listener.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self, weak listener] in
            guard let self, let listener, self.listener === listener else { return }
            fputs("Pairing test did not finish.\n", stderr)
            exit(1)
        }
    }

    func browse() {
        let browser = NWBrowser(for: .bonjour(type: LocalPairing.serviceType, domain: "local."), using: .tcp)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, let endpoint = results.first(where: {
                if case .service(let name, _, _, _) = $0.endpoint { return name == String(self.service) }
                return false
            })?.endpoint else { return }
            self.browser?.cancel()
            self.browser = nil
            self.connect(endpoint)
        }
        browser.start(queue: .main)
    }

    func connect(_ endpoint: NWEndpoint) {
        guard !connectionStarted else { return }
        connectionStarted = true
        let watch = PairingSession(connection: NWConnection(to: endpoint, using: .tcp),
                                   name: "Test Watch", role: .watch, mode: mode)
        self.watch = watch
        watch.onRequest = { [weak self, weak watch] request in
            self?.watchRequest = request
            if request.mode == .discovery {
                watch?.approve()
            } else {
                self?.approveManualIfReady()
            }
        }
        watch.onComplete = { [weak self] key, _ in self?.done(key) }
        watch.start()
    }

    func validateRequests() {
        guard let macRequest, let watchRequest else {
            preconditionFailure("Both devices must receive the pairing request")
        }
        precondition(macRequest.name == "Test Watch" && watchRequest.name == "Test Mac")
        precondition(macRequest.mode == mode && watchRequest.mode == mode)
        precondition(macRequest.pin == watchRequest.pin)
        if mode == .manual {
            precondition(watchRequest.pin.flatMap(LocalPairing.pin) != nil)
        } else {
            precondition(watchRequest.pin == nil)
        }
    }

    func approveManualIfReady() {
        guard macRequest != nil, watchRequest != nil else { return }
        validateRequests()
        mac?.onPeerApproval = { [weak self, weak mac] in
            guard let self else { return }
            precondition(self.keys.isEmpty, "One approval must not complete pairing")
            mac?.approve()
        }
        watch?.approve()
    }

    func done(_ key: PairingKey) {
        keys.append(key)
        guard keys.count == 2 else { return }
        precondition(keys[0] == keys[1] && key.supportsDirectConnection)
        listener?.cancel()
        if mode == .discovery {
            try! start(.manual)
        } else {
            print("Pairing: Bonjour discovery without a PIN, direct 4-digit verification and two-party approval passed.")
            exit(0)
        }
    }
}
