import CryptoKit
import Foundation
import Network

@main
struct LinkSmoke {
    static func main() {
        let code = PairingKey(SymmetricKey(size: .bits256))
        precondition(PairingKey(stored: code.value) == code)
        precondition(PairingKey(stored: Data("1234".utf8)) == nil)
        precondition(PairingKey(stored: Data("0123456789ABCDEFGHJK".utf8))?.supportsDirectConnection == false)
        let payload = Data([0x12, 0x34, 0x56, 0x78])
        let frame = AudioWire.Frame(kind: .audio, sequence: 92, timestamp: 123, body: payload)
        let header = AudioWire.Frame.parseHeader(Data(frame.encoded.prefix(AudioWire.headerSize)))
        precondition(header?.0 == .audio && header?.1 == 4 && header?.2 == 92 && header?.3 == 123)
        var invalid = Data(frame.encoded.prefix(AudioWire.headerSize))
        invalid[0] = 0
        precondition(AudioWire.Frame.parseHeader(invalid) == nil)
        invalid[0] = AudioWire.version
        invalid[3] = 3
        precondition(AudioWire.Frame.parseHeader(invalid) == nil)
        let trial = Trial(code: code, payload: payload)
        trial.run()
        withExtendedLifetime(trial) { dispatchMain() }
    }
}

private final class Trial {
    let code: PairingKey
    let payload: Data
    var receiver: Receiver!
    var browser: NWBrowser?
    var link: Link?
    var wrongKey: NWConnection?
    var checkedDirect = false
    var state: Receiver.State = .unpaired
    var sends = 0
    var closes = 0
    var wrongKeyAttempted = false
    var discoveryStarted = false

    init(code: PairingKey, payload: Data) {
        self.code = code
        self.payload = payload
        receiver = Receiver(name: "Test Mac", directPort: .any, onState: { [weak self] in self?.stateChanged($0) },
                            onAudio: { [weak self] in self?.received($0) },
                            onClear: { [weak self] in self?.closes += 1 })
    }

    func run() {
        receiver.setDriverAvailable(true)
        receiver.configure(code)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [self] in
            fputs("Link timed out: \(state), audio packets: \(sends)\n", stderr)
            exit(1)
        }
    }

    func stateChanged(_ newState: Receiver.State) {
        state = newState
        switch newState {
        case .waiting where sends == 0 && !discoveryStarted:
            discoveryStarted = true
            let browser = NWBrowser(for: .bonjour(type: AudioWire.serviceType, domain: "local."), using: .tcp)
            self.browser = browser
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self, let endpoint = results.first(where: {
                    if case .service(let name, _, _, _) = $0.endpoint { return name == self.code.serviceName }
                    return false
                })?.endpoint else { return }
                self.browser?.cancel()
                self.browser = nil
                self.checkWrongKey(endpoint)
            }
            browser.start(queue: .main)
        case .waiting where sends == 2:
            precondition(wrongKeyAttempted && checkedDirect && closes >= 3)
            print("Link: Bonjour, TLS authentication, direct TLS audio, framing, PCM, reconnect and stop passed.")
            exit(0)
        default:
            break
        }
    }

    func checkWrongKey(_ endpoint: NWEndpoint) {
        let connection = NWConnection(to: endpoint, using: PairingKey(SymmetricKey(size: .bits256)).parameters())
        wrongKey = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .preparing:
                self?.wrongKeyAttempted = true
            case .ready:
                fatalError("TLS accepted an incorrect pairing key")
            default:
                break
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
            connect(endpoint)
        }
    }

    func connect(_ endpoint: NWEndpoint) {
        let link = Link(NWConnection(to: endpoint, using: code.parameters()))
        self.link = link
        link.onReady = { [weak link] in link?.send(.hello, body: LinkText.encoded("Apple Watch")) }
        link.onFrame = { [weak self, weak link] frame in
            guard let self, let link else { return }
            switch frame.kind {
            case .welcome:
                precondition(LinkText.decoded(frame.body) == "Test Mac")
                link.send(.audio, body: self.payload)
                link.send(.ping)
            case .pong where self.sends == 1:
                link.cancel()
                guard let port = self.receiver.listeningDirectPort else { fatalError("Direct audio listener unavailable") }
                let direct = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
                self.checkedDirect = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.connect(direct) }
            case .pong where self.sends == 2:
                link.send(.stop)
            default:
                fatalError("Unexpected frame")
            }
        }
        link.start()
    }

    func received(_ data: Data) {
        precondition(data == payload && state == .streaming("Apple Watch"))
        sends += 1
    }
}
