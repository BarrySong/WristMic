import AVFAudio
import Foundation
import Network
import SwiftUI
import WatchKit

@MainActor
final class WatchModel: ObservableObject {
    enum Phase: Equatable {
        case unpaired, idle, requesting, connecting, waitingForAudio, streaming, inputUnavailable, reconnecting, interrupted, failure
    }

    @Published private(set) var phase: Phase = .unpaired
    @Published private(set) var macName: String?
    @Published private(set) var detail: String?
    @Published private(set) var hasPaired = false
    private var code: PairingKey?
    private var canUseKeychain = true
    private let capture = Capture()
    private var directHost: String?
    private(set) lazy var pairing = WatchPairing(capture: capture) { [weak self] key, name, host in
        self?.savePairing(key, mac: name, directHost: host)
    }
    private var browser: NWBrowser?
    private var link: Link?
    private var timer: Timer?
    private var generation = UUID()
    private var capturing = false
    private var welcomed = false
    private var sending = false
    private var pending: [(Data, UInt64)] = []
    private var lastReply: UInt64 = 0
    private var lastPCM: UInt64 = 0
    private var didLogPCM = false
    private var attemptSince: UInt64 = 0
    private var retryAfter: UInt64 = 0
    private var retryCount = 0
    private var endpoint: NWEndpoint?
    private var connectedOnce = false
    private var receivedInputUnavailable = false
    private var sentAudio = false
    private var recoveredCapture = false
    private var blockedRoute = false
    private var failedRoutes = 0
    private var lastRouteRecovery: UInt64?
    private var networkDenied = false
    #if DEBUG && targetEnvironment(simulator)
    private var simulatedSession = false
    #endif

    init(loadPairing: Bool = true) {
        guard loadPairing else { return }
        do {
            code = try PairingKeychain.load()
            hasPaired = code != nil
            directHost = hasPaired ? UserDefaults.standard.string(forKey: "pairedMacAddress") : nil
            macName = hasPaired ? UserDefaults.standard.string(forKey: "pairedMac") : nil
            phase = hasPaired ? .idle : .unpaired
        } catch {
            canUseKeychain = false
            phase = .failure
            detail = "配对信息暂时无法读取。请解锁手表后重新打开应用。"
        }
    }

    #if DEBUG
    static func preview(_ phase: Phase, interactive: Bool = false) -> WatchModel {
        let model = WatchModel(loadPairing: false)
        model.phase = phase
        model.hasPaired = true
        model.macName = "工作室的 MacBook Pro"
        if phase == .reconnecting {
            model.detail = "暂时连不上配对的 Mac，正在自动重试。"
        }
        #if targetEnvironment(simulator)
        model.simulatedSession = interactive
        #endif
        return model
    }

    static func previewPairing(_ pairing: WatchPairing) -> WatchModel {
        let model = WatchModel(loadPairing: false)
        model.pairing = pairing
        return model
    }
    #endif

    var active: Bool {
        [.requesting, .connecting, .waitingForAudio, .streaming, .inputUnavailable, .reconnecting, .interrupted].contains(phase)
    }

    private func savePairing(_ key: PairingKey, mac: String, directHost: String?) {
        do {
            try PairingKeychain.save(key)
            code = key
            hasPaired = true
            macName = mac
            self.directHost = directHost
            UserDefaults.standard.set(mac, forKey: "pairedMac")
            UserDefaults.standard.set(directHost, forKey: "pairedMacAddress")
            phase = .idle
            detail = nil
        } catch {
            detail = "无法保存连接信息。请解锁手表后重试。"
        }
    }

    func forget() {
        guard !active else { return }
        #if DEBUG && targetEnvironment(simulator)
        if simulatedSession {
            phase = .unpaired
            hasPaired = false
            macName = nil
            return
        }
        #endif
        do {
            try PairingKeychain.remove()
            canUseKeychain = true
            code = nil
            hasPaired = false
            macName = nil
            UserDefaults.standard.removeObject(forKey: "pairedMac")
            UserDefaults.standard.removeObject(forKey: "pairedMacAddress")
            directHost = nil
            phase = .unpaired
            detail = nil
        } catch {
            phase = .failure
            detail = "无法删除配对信息。请解锁手表后重试。"
        }
    }

    func start() {
        #if DEBUG && targetEnvironment(simulator)
        if simulatedSession, !active {
            simulateConnection()
            return
        }
        #endif
        guard !active, let code, canUseKeychain else { return }
        recoveredCapture = false
        lastRouteRecovery = nil
        let token = UUID()
        generation = token
        phase = .requesting
        detail = nil
        Task {
            let allowed = await Capture.requestPermission()
            guard generation == token, phase == .requesting else { return }
            guard allowed else {
                phase = .failure
                detail = "麦克风权限未开启。请在 Apple Watch 的设置中允许麦克风访问。"
                return
            }
            do {
                try await startCapture(token)
                guard generation == token else { return }
                beginNetwork(code)
            } catch {
                guard generation == token else { return }
                finish(.failure, message: "无法启用麦克风。请结束通话或其他录音后重试。")
            }
        }
    }

    func stop() {
        guard active else { return }
        #if DEBUG && targetEnvironment(simulator)
        if simulatedSession {
            generation = UUID()
            phase = .idle
            detail = nil
            return
        }
        #endif
        finish(hasPaired ? .idle : .unpaired, reportStop: true)
        WKInterfaceDevice.current().play(.stop)
    }

    func retryConnection() {
        #if DEBUG && targetEnvironment(simulator)
        if simulatedSession, phase == .reconnecting {
            simulateConnection()
            return
        }
        #endif
        guard phase == .reconnecting, capturing, let code else { return }
        recoverCapture(code, dueToNetwork: true)
    }

    #if DEBUG && targetEnvironment(simulator)
    private func simulateConnection() {
        let token = UUID()
        generation = token
        phase = .connecting
        detail = nil
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, self.generation == token else { return }
            self.phase = .streaming
        }
    }
    #endif

    func handleInterruption(_ rawType: UInt, options: UInt) {
        guard let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        if !hasPaired, type == .began { pairing.interrupted() }
        guard active else { return }
        switch type {
        case .began:
            guard phase != .requesting, phase != .interrupted else { return }
            generation = UUID()
            capture.stop()
            capturing = false
            closeNetwork(reportStop: true)
            phase = .interrupted
            detail = "麦克风被系统暂时中断。"
        case .ended:
            guard phase == .interrupted, let code else { return }
            guard AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) else {
                finish(.failure, message: "麦克风会话已中断，请重新开始收音。")
                return
            }
            let token = generation
            Task {
                do {
                    try await startCapture(token)
                    guard generation == token else { return }
                    beginNetwork(code)
                } catch {
                    guard generation == token else { return }
                    finish(.failure, message: "麦克风恢复失败，请重新开始收音。")
                }
            }
        @unknown default:
            break
        }
    }

    func audioServiceReset() {
        if !hasPaired { pairing.interrupted() }
        guard active, phase != .requesting else { return }
        finish(.failure, message: "音频服务已重置，请重新开始收音。")
    }

    private func startCapture(_ token: UUID) async throws {
        let mailbox = CaptureMailbox { [weak self] batch in
            guard let self, self.generation == token, self.capturing else { return }
            if self.pending.isEmpty, !self.sentAudio, !self.didLogPCM {
                self.didLogPCM = true
                self.trace("First microphone audio frame available")
            }
            self.lastPCM = self.now
            self.pending.append(contentsOf: batch)
            self.trimPending()
            self.flushAudio()
        }
        try await capture.start(maintainStreamingSession: true) { data, timestamp in mailbox.push(data, at: timestamp) }
        guard generation == token else { return }
        lastPCM = now
        didLogPCM = false
        capturing = true
        trace("Microphone engine started")
    }

    private func beginNetwork(_ code: PairingKey, reconnecting: Bool = false) {
        phase = reconnecting ? .reconnecting : .connecting
        if reconnecting { detail = "正在尝试重新连接配对的 Mac。" }
        attemptSince = now
        retryAfter = now
        retryCount = 0
        failedRoutes = 0
        lastReply = now
        connectedOnce = false
        networkDenied = false
        let browser = NWBrowser(for: .bonjour(type: AudioWire.serviceType, domain: "local."), using: .tcp)
        self.browser = browser
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                switch state {
                case .ready:
                    self.networkDenied = false
                case .waiting(.dns(let error)), .failed(.dns(let error)):
                    // kDNSServiceErr_PolicyDenied
                    if error == -65570 { self.networkDenied = true }
                default:
                    break
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                self.endpoint = results.first { result in
                    if case .service(let name, _, _, _) = result.endpoint { return name == code.serviceName }
                    return false
                }?.endpoint
                self.tryConnect()
            }
        }
        browser.start(queue: .main)
        tryConnect()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private var now: UInt64 { DispatchTime.now().uptimeNanoseconds }
    private let second: UInt64 = 1_000_000_000

    private func tryConnect() {
        guard link == nil, now >= retryAfter, let code else { return }
        var routes: [(NWEndpoint, Bool)] = []
        if let directHost {
            let target = NWEndpoint.hostPort(host: NWEndpoint.Host(directHost), port: AudioWire.directPort)
            routes = [(target, true), (target, false)]
        }
        if let endpoint { routes.append((endpoint, false)) }
        guard !routes.isEmpty else { return }

        let (target, wifiOnly) = routes[retryCount % routes.count]
        let parameters = code.parameters()
        parameters.preferNoProxies = true
        parameters.prohibitedInterfaceTypes = [.cellular]
        if wifiOnly {
            parameters.requiredInterfaceType = .wifi
            (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        }
        blockedRoute = false
        trace("Opening audio link: " + (wifiOnly ? "IPv4 Wi-Fi" : "local network"))
        let link = Link(NWConnection(to: target, using: parameters), waitForInitialConnectivity: true)
        self.link = link
        lastReply = now
        link.onReady = { [weak self, weak link] in
            guard let self, let link, self.link === link else { return }
            self.lastReply = self.now
            self.trace("Authenticated audio transport ready")
            link.send(.hello, body: LinkText.encoded("Apple Watch"))
        }
        link.onFrame = { [weak self, weak link] frame in
            guard let self, let link, self.link === link else { return }
            self.received(frame, from: link)
        }
        link.onWaiting = { [weak self, weak link] error in
            guard let self, let link, self.link === link else { return }
            self.transportBlocked(error)
            if self.blockedRoute { self.connectionLost() }
        }
        link.onEnd = { [weak self, weak link] error in
            guard let self, let link, self.link === link else { return }
            if let error { self.transportBlocked(error) }
            self.connectionLost()
        }
        link.start()
    }

    private func received(_ frame: AudioWire.Frame, from link: Link) {
        lastReply = now
        switch frame.kind {
        case .welcome where !welcomed:
            guard let name = LinkText.decoded(frame.body) else { connectionLost(); return }
            macName = name
            UserDefaults.standard.set(name, forKey: "pairedMac")
            welcomed = true
            connectedOnce = true
            retryCount = 0
            failedRoutes = 0
            phase = .waitingForAudio
            detail = nil
            trace("Mac accepted the audio session")
            flushAudio()
        case .pong where welcomed:
            break
        case .unavailable where welcomed:
            receivedInputUnavailable = true
            if sentAudio { showActiveAudio() }
        case .inputReady where welcomed:
            receivedInputUnavailable = false
            if sentAudio { showActiveAudio() }
        default:
            connectionLost()
        }
    }

    private func connectionLost() {
        link?.cancel()
        link = nil
        if welcomed { attemptSince = now }
        welcomed = false
        sending = false
        sentAudio = false
        receivedInputUnavailable = false
        if blockedRoute { failedRoutes += 1 }
        if connectedOnce || blockedRoute {
            phase = .reconnecting
            detail = "暂时连不上配对的 Mac，正在自动重试。"
        }
        let delay = min(1 << min(retryCount, 3), 8)
        retryCount += 1
        retryAfter = now + UInt64(delay) * second
        trimPending()
    }

    private func tick() {
        guard capturing else { return }
        let time = now
        if time - lastPCM >= 6 * second {
            if !recoveredCapture, let code {
                recoverCapture(code)
            } else {
                finish(.failure, message: "手表麦克风未返回音频。请结束其它录音后重试。")
            }
            return
        }
        if let link {
            if time - lastReply >= 5 * second {
                trace("Audio connection timed out")
                connectionLost()
            } else if welcomed {
                link.send(.ping)
            }
        }
        let discoveryDenied = networkDenied && directHost == nil
        let connectTimedOut = now - attemptSince >= 15 * second
        if !welcomed, discoveryDenied || connectTimedOut {
            phase = .reconnecting
            detail = discoveryDenied
                ? "手表无法使用局域网发现。请检查手表的局域网权限。"
                : "仍未连上配对的 Mac，正在自动重试。"
        }
        if link == nil {
            // Recovery can be needed more than once before the Mac replies.
            let recoveryAllowed = lastRouteRecovery.map { now - $0 >= 20 * second } ?? true
            let routeLimit = directHost != nil && endpoint != nil ? 3 : 2
            if !discoveryDenied, recoveryAllowed, failedRoutes >= routeLimit || connectTimedOut, let code {
                recoverCapture(code, dueToNetwork: true)
            } else {
                tryConnect()
            }
        }
    }

    private func trimPending() {
        let oldest = now - min(now, 500_000_000)
        pending.removeAll { $0.1 < oldest }
        if pending.count > 32 { pending.removeFirst(pending.count - 32) }
    }

    private func flushAudio() {
        guard welcomed, !sending, let link else { return }
        trimPending()
        guard !pending.isEmpty else { return }
        let packet = pending.removeFirst()
        var data = packet.0
        let timestamp = packet.1
        while let next = pending.first, data.count + next.0.count <= AudioWire.maxPCMBytes {
            data.append(pending.removeFirst().0)
        }
        sending = true
        link.send(.audio, body: data, timestamp: timestamp) { [weak self, weak link] in
            guard let self, let link, self.link === link else { return }
            self.sending = false
            if !self.sentAudio {
                self.sentAudio = true
                self.trace("First audio packet sent")
                self.showActiveAudio()
                WKInterfaceDevice.current().play(.success)
            }
            self.flushAudio()
        }
    }

    private func showActiveAudio() {
        phase = receivedInputUnavailable ? .inputUnavailable : .streaming
        detail = receivedInputUnavailable ? "正在向 Mac 发送音频。系统虚拟麦克风尚未就绪。" : nil
    }

    private func transportBlocked(_ error: NWError) {
        trace("Audio transport issue: " + error.debugDescription)
        switch error {
        case .posix(.ENETDOWN), .posix(.ENETUNREACH), .posix(.EHOSTUNREACH), .posix(.ECONNABORTED):
            blockedRoute = true
        default:
            break
        }
    }

    private func recoverCapture(_ code: PairingKey, dueToNetwork: Bool = false) {
        if dueToNetwork {
            lastRouteRecovery = now
            trace("Restarting capture and discovery after audio connection failure")
        } else {
            recoveredCapture = true
            trace("Restarting microphone after a missing input callback")
        }
        let token = UUID()
        generation = token
        capture.stop()
        capturing = false
        closeNetwork(reportStop: true)
        phase = .requesting
        detail = dueToNetwork ? "正在恢复手表的收音连接。" : "正在重新启动手表麦克风。"
        Task {
            do {
                try await Task.sleep(for: .milliseconds(300))
                guard generation == token else { return }
                try await startCapture(token)
                guard generation == token else { return }
                beginNetwork(code, reconnecting: dueToNetwork)
            } catch {
                guard generation == token else { return }
                finish(.failure, message: "手表麦克风恢复失败。请重新开始收音。")
            }
        }
    }

    private func trace(_ message: String) {
        #if DEBUG
        FileHandle.standardOutput.write(Data(("\(Date().timeIntervalSince1970) [WristMic audio] " + message + "\n").utf8))
        #endif
    }

    private func closeNetwork(reportStop: Bool) {
        timer?.invalidate()
        timer = nil
        browser?.cancel()
        browser = nil
        endpoint = nil
        pending.removeAll()
        sending = false
        let previous = link
        link = nil
        if reportStop, welcomed, let previous {
            previous.send(.stop) { [weak previous] in previous?.cancel() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { previous.cancel() }
        } else {
            previous?.cancel()
        }
        welcomed = false
        sentAudio = false
        receivedInputUnavailable = false
    }

    private func finish(_ phase: Phase, message: String? = nil, reportStop: Bool = false) {
        generation = UUID()
        capture.stop()
        capturing = false
        closeNetwork(reportStop: reportStop)
        self.phase = phase
        detail = message
        if let message { trace(message) }
    }
}

// Keep at most one delivery scheduled when the UI queue stalls.
private final class CaptureMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var batch: [(Data, UInt64)] = []
    private let consume: @MainActor ([(Data, UInt64)]) -> Void

    init(consume: @escaping @MainActor ([(Data, UInt64)]) -> Void) {
        self.consume = consume
    }

    func push(_ data: Data, at timestamp: UInt64) {
        lock.lock()
        let shouldSchedule = batch.isEmpty
        if batch.count == 32 { batch.removeFirst() }
        batch.append((data, timestamp))
        lock.unlock()
        if shouldSchedule {
            DispatchQueue.main.async { [self] in
                lock.lock()
                let ready = batch
                batch.removeAll(keepingCapacity: true)
                lock.unlock()
                consume(ready)
            }
        }
    }
}
