import Foundation
import Network
import SwiftUI
import WatchKit

@MainActor
final class WatchPairing: ObservableObject {
    enum Phase { case idle, preparing, scanning, choosing, enteringAddress, contacting, review, confirming }

    struct NearbyMac: Identifiable {
        let id: String
        let name: String
        let endpoint: NWEndpoint
        var directHost: String? = nil
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var nearby: [NearbyMac] = []
    @Published private(set) var request: PairingSession.Request?
    @Published private(set) var macApproved = false
    @Published private(set) var message: String?
    @Published var address = ""

    private let capture: Capture
    private let onComplete: (PairingKey, String, String?) -> Void
    private var browser: NWBrowser?
    private var lanScan: LanScan?
    private var lanStart: DispatchWorkItem?
    private var bonjourMacs: [String: NearbyMac] = [:]
    private var lanMacs: [String: NearbyMac] = [:]
    private var pendingDeviceID: String?
    private var session: PairingSession?
    private var timer: DispatchWorkItem?
    private var hasAudioSession = false
    private var attemptMode: PairingMode?
    private var generation = UUID()
    #if DEBUG && targetEnvironment(simulator)
    private var previewDevices: [NearbyMac]?
    #endif

    init(capture: Capture, onComplete: @escaping (PairingKey, String, String?) -> Void) {
        self.capture = capture
        self.onComplete = onComplete
    }

    #if DEBUG
    static func preview(_ phase: Phase, multiple: Bool = false, mode: PairingMode = .manual) -> WatchPairing {
        let model = WatchPairing(capture: Capture()) { _, _, _ in }
        model.phase = phase
        let names = multiple ? ["书房 Mac", "MacBook Air"] : ["书房 Mac"]
        let devices = names.map { name in
            NearbyMac(id: name, name: name,
                      endpoint: .service(name: name, type: LocalPairing.serviceType, domain: "local.", interface: nil))
        }
        #if targetEnvironment(simulator)
        model.previewDevices = devices
        #endif
        switch phase {
        case .choosing:
            model.nearby = devices
        case .review, .confirming:
            model.request = PairingSession.Request(name: "书房 Mac", mode: mode, pin: mode == .manual ? "6042" : nil)
        default:
            break
        }
        return model
    }
    #endif

    func scan() {
        #if DEBUG && targetEnvironment(simulator)
        if let previewDevices {
            nearby = previewDevices
            phase = .choosing
            return
        }
        #endif
        prepare { [weak self] in self?.startBrowser() }
    }

    func showManual() {
        clear()
        message = nil
        phase = .enteringAddress
    }

    func connectManually() {
        guard let host = LocalPairing.address(address) else {
            message = "请输入 Mac 上显示的 IPv4 地址。"
            return
        }
        prepare(mode: .manual) { [weak self] in
            self?.connect(.hostPort(host: NWEndpoint.Host(host), port: LocalPairing.port), mode: .manual, host: host)
        }
    }

    func choose(_ mac: NearbyMac) {
        guard phase == .choosing else { return }
        #if DEBUG && targetEnvironment(simulator)
        if previewDevices != nil {
            receivePairingRequest(.init(name: mac.name, mode: .discovery, pin: nil))
            return
        }
        #endif
        if hasAudioSession {
            connectDiscovered(mac)
        } else {
            prepare(mode: .discovery, keepResults: true) { [weak self] in
                self?.connectDiscovered(mac)
            }
        }
    }

    private func connectDiscovered(_ mac: NearbyMac) {
        pendingDeviceID = mac.id
        let mac = lanMacs[mac.id] ?? mac
        connect(mac.endpoint, mode: .discovery, host: mac.directHost)
    }

    func approve() {
        guard phase == .review, request != nil else { return }
        phase = .confirming
        session?.approve()
    }

    func cancel(message: String? = nil) {
        clear()
        self.message = message
        phase = .idle
    }

    func interrupted() {
        guard phase != .idle, phase != .enteringAddress else { return }
        pause(message: "麦克风会话已中断，请重试。")
    }

    private func prepare(mode: PairingMode? = nil, keepResults: Bool = false, _ proceed: @escaping () -> Void) {
        clear(keepResults: keepResults)
        attemptMode = mode
        message = nil
        phase = .preparing
        let token = generation
        Task {
            let allowed = await Capture.requestPermission()
            guard generation == token else { return }
            guard allowed else {
                pause(message: "请在手表设置中允许麦克风访问，再重试。")
                return
            }
            do {
                try await capture.start { _, _ in }
                guard generation == token else { return }
                hasAudioSession = true
                proceed()
            } catch {
                guard generation == token else { return }
                pause(message: "无法启动局域网连接。请结束通话或录音后重试。")
            }
        }
    }

    private func startBrowser() {
        phase = .scanning
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: LocalPairing.serviceType, domain: "local."), using: .tcp)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                self.found(results)
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                if case .failed = state {
                    self.browser = nil
                    browser.cancel()
                    self.trace("Bonjour unavailable; continuing IPv4 discovery")
                }
            }
        }
        schedule(after: 22) { [weak self] in
            guard let self, self.nearby.isEmpty else { return }
            self.pause(message: "没有找到 Mac。请打开 Mac 端，并确认两端在同一局域网。")
        }
        browser.start(queue: .main)
        scheduleLANScan(after: 0.8, retries: 2)
    }

    private func found(_ results: Set<NWBrowser.Result>) {
        let interfaces = LanInterface.active()
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            var id = result.endpoint.debugDescription
            var directHost: String?
            if case .bonjour(let record) = result.metadata {
                if let text = record[LanDiscovery.identifierKey], let uuid = UUID(uuidString: text) {
                    id = uuid.uuidString
                    let addresses = (record[LanDiscovery.addressesKey] ?? "").split(separator: ",").map(String.init)
                    directHost = LanInterface.matchingAddress(in: addresses, interfaces: interfaces)
                }
            }
            let endpoint = directHost.map {
                NWEndpoint.hostPort(host: NWEndpoint.Host($0), port: LocalPairing.port)
            } ?? result.endpoint
            bonjourMacs[id] = NearbyMac(id: id, name: name, endpoint: endpoint, directHost: directHost)
        }
        publishResults()
    }

    private func scheduleLANScan(after delay: TimeInterval, retries: Int) {
        lanStart?.cancel()
        let start = DispatchWorkItem { [weak self] in
            guard let self, self.hasAudioSession else { return }
            let targets = LanScan.localTargets(LanInterface.active())
            if targets.isEmpty {
                if retries > 0 { self.scheduleLANScan(after: 2, retries: retries - 1) }
                return
            }
            self.trace("IPv4 discovery query target count: " + String(targets.count))
            let scan = LanScan(targets: targets, onDevice: { [weak self] device in
                self?.foundViaLAN(device)
            }, onFinish: { [weak self] in
                self?.lanScan = nil
            })
            self.lanScan = scan
            scan.start()
        }
        lanStart = start
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: start)
    }

    private func foundViaLAN(_ device: LanDiscovery.Device) {
        let id = device.id.uuidString
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(device.host), port: LocalPairing.port)
        lanMacs[id] = NearbyMac(id: id, name: device.name, endpoint: endpoint, directHost: device.host)
        publishResults()
    }

    private func publishResults() {
        // Keep the last visible results during a brief Bonjour interruption.
        nearby = bonjourMacs.merging(lanMacs) { _, lan in lan }.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        if phase == .scanning, !nearby.isEmpty {
            phase = .choosing
            expireResults()
        }
    }

    private func expireResults() {
        schedule(after: LocalPairing.lifetime) { [weak self] in self?.pause(message: "搜索已暂停，点选 Mac 可重试。") }
    }

    private func connect(_ endpoint: NWEndpoint, mode: PairingMode, host: String?, wifiOnly: Bool = true) {
        attemptMode = mode
        message = nil
        phase = .contacting
        session?.cancel()

        let parameters = NWParameters.tcp
        parameters.preferNoProxies = true
        parameters.prohibitedInterfaceTypes = [.cellular]
        if wifiOnly {
            parameters.requiredInterfaceType = .wifi
            (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        }

        trace("Connecting via " + (wifiOnly ? "IPv4 Wi-Fi" : "local route") + " (" + String(describing: mode) + ")")
        let session = PairingSession(connection: NWConnection(to: endpoint, using: parameters),
                                     name: WKInterfaceDevice.current().name, role: .watch, mode: mode)
        self.session = session

        var transportReady = false
        var lastError: NWError?
        let retryOrFail: (String) -> Void = { [weak self] message in
            guard let self else { return }
            if !transportReady, host == nil, let id = self.pendingDeviceID, let mac = self.lanMacs[id] {
                self.connect(mac.endpoint, mode: mode, host: mac.directHost)
            } else if wifiOnly, !transportReady {
                self.connect(endpoint, mode: mode, host: host, wifiOnly: false)
            } else {
                self.attemptFailed(message: message)
            }
        }
        session.onTransportReady = { [weak self, weak session] in
            guard let self, let session, self.session === session else { return }
            transportReady = true
            self.trace("TCP connected; waiting for peer")
        }
        session.onTransportIssue = { [weak self, weak session] error in
            guard let self, let session, self.session === session else { return }
            lastError = error
            self.trace("Transport: " + error.debugDescription)
        }
        schedule(after: wifiOnly ? 6 : 12) { [weak self, weak session] in
            guard let self, let session, self.session === session else { return }
            self.trace("Deadline expired, TCP ready: " + String(transportReady))
            retryOrFail(self.connectionMessage(ready: transportReady, error: lastError))
        }
        session.onRequest = { [weak self, weak session] request in
            guard let self, let session, self.session === session else { return }
            self.receivePairingRequest(request)
        }
        session.onPeerApproval = { [weak self, weak session] in
            guard let self, let session, self.session === session else { return }
            self.macApproved = true
            self.trace("Mac approval received")
        }
        session.onComplete = { [weak self, weak session] key, request in
            guard let self, let session, self.session === session else { return }
            self.session = nil
            self.cancel()
            self.onComplete(key, request.name, host)
            WKInterfaceDevice.current().play(.success)
        }
        session.onEnd = { [weak self, weak session] in
            guard let self, let session, self.session === session else { return }
            self.trace("Pairing connection ended")
            if self.phase == .contacting {
                retryOrFail(self.connectionMessage(ready: transportReady, error: lastError))
            } else {
                self.attemptFailed(message: "连接已中断。请确认 Mac 端已打开，再试一次。")
            }
        }
        session.start()
    }

    private func receivePairingRequest(_ request: PairingSession.Request) {
        timer?.cancel()
        trace("Pairing response received")
        self.request = request
        if request.mode == .discovery {
            // Choosing the discovered Mac is already the Watch's approval.
            phase = .confirming
            session?.approve()
        } else {
            phase = .review
        }
    }

    private func connectionMessage(ready: Bool, error: NWError?) -> String {
        if ready { return "已连到 Mac，但未收到配对回应。请确认 Mac 端的「手腕麦克风」已打开。" }
        switch error {
        case .posix(.ENETDOWN), .posix(.ENETUNREACH), .posix(.EHOSTUNREACH):
            return "手表无法访问 Mac。请在手表的 Wi-Fi 设置里核对网络。"
        case .posix(.ECONNREFUSED):
            return "Mac 拒绝了连接。请打开 Mac 端的「手腕麦克风」再试。"
        default:
            return "没有连到 Mac。请确认手表和 Mac 已连接同一个 Wi-Fi。"
        }
    }

    private func trace(_ message: String) {
        #if DEBUG
        FileHandle.standardOutput.write(Data(("[WristMic] " + message + "\n").utf8))
        #endif
    }

    private func attemptFailed(message: String) {
        guard attemptMode == .discovery, !nearby.isEmpty else {
            pause(message: message)
            return
        }
        session?.cancel()
        session = nil
        request = nil
        macApproved = false
        attemptMode = nil
        self.message = message
        phase = .choosing
        expireResults()
    }

    private func pause(message: String) {
        let manual = attemptMode == .manual
        clear(keepResults: !manual)
        self.message = message
        phase = manual ? .enteringAddress : nearby.isEmpty ? .idle : .choosing
    }

    private func schedule(after seconds: TimeInterval, _ action: @escaping () -> Void) {
        timer?.cancel()
        let action = DispatchWorkItem(block: action)
        timer = action
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: action)
    }

    private func clear(keepResults: Bool = false) {
        generation = UUID()
        timer?.cancel()
        browser?.cancel()
        browser = nil
        lanStart?.cancel()
        lanStart = nil
        lanScan?.cancel()
        lanScan = nil
        pendingDeviceID = nil
        session?.cancel()
        session = nil
        capture.stop()
        hasAudioSession = false
        attemptMode = nil
        if !keepResults {
            bonjourMacs = [:]
            lanMacs = [:]
            nearby = []
        }
        request = nil
        macApproved = false
    }
}
