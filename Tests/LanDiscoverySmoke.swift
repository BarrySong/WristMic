import Foundation
import Network

@main
struct LanDiscoverySmoke {
    static func main() {
        let oldQuery = LanDiscovery.query()
        let query = LanDiscovery.query()
        let id = UUID()
        precondition(LanDiscovery.response(for: Data("invalid".utf8), id: id, name: "Mac") == nil)
        let answer = LanDiscovery.response(for: query, id: id, name: "Mac")!
        precondition(LanDiscovery.parse(answer, for: oldQuery, host: "192.168.0.3") == nil)
        precondition(LanDiscovery.parse(answer, for: query, host: "192.168.0.3")?.id == id)

        let narrow = LanInterface(address: 0xC0A80081, mask: 0xFFFFFF80)
        precondition(narrow.neighbors.count == 125)
        precondition(narrow.neighbors.first == 0xC0A80082 && narrow.neighbors.last == 0xC0A800FE)
        let wide = LanInterface(address: 0x0A140201, mask: 0xFFFF0000)
        precondition(wide.neighbors.count == 255)
        precondition(LanInterface.matchingAddress(in: ["192.168.1.2", "192.168.0.130"], interfaces: [narrow]) == "192.168.0.130")
        precondition(LanInterface.matchingAddress(in: ["192.168.0.127", narrow.host], interfaces: [narrow]) == nil)

        guard let local = LanInterface.active().first else {
            print("LAN discovery message and subnet checks passed; no IPv4 interface for integration test.")
            return
        }
        let trial = Trial(local: local)
        trial.run()
        withExtendedLifetime(trial) { dispatchMain() }
    }
}

private final class Trial {
    private let local: LanInterface
    private let server = PairingServer(name: "LAN test Mac", port: .any)
    private var scan: LanScan?
    private var watch: PairingSession?
    private var serverKey: PairingKey?
    private var watchKey: PairingKey?
    private var didStartScan = false

    init(local: LanInterface) {
        self.local = local
    }

    func run() {
        server.onAvailability = { [weak self] ready in
            guard let self, ready, let port = self.server.directPort, !self.didStartScan else { return }
            self.didStartScan = true
            self.probe(port)
        }
        server.onRequest = { [weak self] request in
            guard let self, let request else { return }
            precondition(request.mode == .discovery && request.pin == nil && request.name == "LAN test Watch")
            self.server.approve()
        }
        server.onComplete = { [weak self] key, _ in self?.serverKey = key; self?.validate() }
        server.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
            fputs("LAN auto-discovery or direct confirmation timed out.\n", stderr)
            exit(1)
        }
    }

    private func probe(_ port: NWEndpoint.Port) {
        let host = local.host
        let scan = LanScan(targets: [.init(host: host, source: host)], port: port, onDevice: { [weak self] device in
            guard let self else { return }
            precondition(device.host == host && device.name == "LAN test Mac")
            self.connect(host, port: port)
        }, onFinish: {})
        self.scan = scan
        scan.start()
    }

    private func connect(_ host: String, port: NWEndpoint.Port) {
        let watch = PairingSession(connection: NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp),
                                   name: "LAN test Watch", role: .watch, mode: .discovery)
        self.watch = watch
        watch.onRequest = { [weak watch] request in
            precondition(request.mode == .discovery && request.pin == nil && request.name == "LAN test Mac")
            watch?.approve()
        }
        watch.onComplete = { [weak self] key, _ in self?.watchKey = key; self?.validate() }
        watch.start()
    }

    private func validate() {
        guard let serverKey, let watchKey else { return }
        precondition(serverKey == watchKey)
        print("LAN discovery: subnet scope, nonce, IPv4 search without Bonjour, and code-free direct confirmation passed.")
        exit(0)
    }
}
