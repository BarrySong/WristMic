import AVFAudio
import Foundation
import Network
import Security
import SwiftUI
import WatchKit

struct WatchPairedMac: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var directHost: String?
    var keyData: Data

    var pairingKey: PairingKey? { PairingKey(stored: keyData) }
}

private enum WatchPairingStore {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.wristmic.pairing",
        kSecAttrAccount as String: "watch-mac-list"
    ]

    static func load() throws -> [WatchPairedMac] {
        var search = query
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &item)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = item as? Data,
              let records = try? JSONDecoder().decode([WatchPairedMac].self, from: data),
              records.allSatisfy({ $0.pairingKey != nil }) else {
            throw PairingKeychain.KeychainError(status: status == errSecSuccess ? errSecDecode : status)
        }
        return records
    }

    static func save(_ records: [WatchPairedMac]) throws {
        guard !records.isEmpty else {
            try remove()
            return
        }
        let data = [kSecValueData as String: try JSONEncoder().encode(records)]
        var status = SecItemUpdate(query as CFDictionary, data as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query.merging(data) { _, new in new }
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw PairingKeychain.KeychainError(status: status) }
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw PairingKeychain.KeychainError(status: status)
        }
    }
}

@MainActor
final class WatchModel: ObservableObject {
    enum Phase: Equatable {
        case unpaired, idle, requesting, connecting, waitingForAudio, streaming, inputUnavailable, reconnecting, interrupted, failure
    }

    @Published private(set) var phase: Phase = .unpaired
    @Published private(set) var macName: String?
    @Published private(set) var detail: String?
    @Published private(set) var hasPaired = false
    @Published private(set) var pairedMacs: [WatchPairedMac] = []
    @Published private(set) var activeMacID: String?
    @Published private(set) var nearbyMacIDs: Set<String> = []
    @Published private(set) var selectionRequestID = 0
    private var code: PairingKey?
    private var canUseKeychain = true
    private let capture = Capture()
    private var directHost: String?
    private(set) lazy var pairing = WatchPairing(capture: capture) { [weak self] key, name, host in
        self?.savePairing(key, mac: name, directHost: host)
    }
    private var browser: NWBrowser?
    private var pairedMacBrowser: NWBrowser?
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
    private var discoveredPairedEndpoints: [String: NWEndpoint] = [:]
    private var preferredMacID: String?
    private var selectionResolved = false
    private var selectionResolutionWork: DispatchWorkItem?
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
    private var simulatedNearbyMacs = false
    #endif

    init(loadPairing: Bool = true) {
        guard loadPairing else { return }
        do {
            var records = try WatchPairingStore.load()
            if records.isEmpty, let legacyKey = try PairingKeychain.load() {
                let migrated = WatchPairedMac(
                    id: UUID().uuidString,
                    name: UserDefaults.standard.string(forKey: "pairedMac") ?? "Mac",
                    directHost: UserDefaults.standard.string(forKey: "pairedMacAddress"),
                    keyData: legacyKey.value
                )
                records = [migrated]
                try WatchPairingStore.save(records)
                try? PairingKeychain.remove()
            }
            pairedMacs = records
            let savedID = UserDefaults.standard.string(forKey: "activePairedMacID")
            if let savedID, let saved = records.first(where: { $0.id == savedID }) {
                activate(saved, persistSelection: false)
            } else if let first = records.first {
                activate(first, persistSelection: true)
            } else {
                hasPaired = false
                phase = .unpaired
            }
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
        let samples = [
            WatchPairedMac(id: "preview-1", name: "工作室的 MacBook Pro", directHost: nil, keyData: Data(repeating: 1, count: 32)),
            WatchPairedMac(id: "preview-2", name: "书房 Mac mini", directHost: nil, keyData: Data(repeating: 2, count: 32))
        ]
        model.pairedMacs = samples
        model.activeMacID = samples[0].id
        if phase == .reconnecting {
            model.detail = "暂时连不上配对的 Mac，正在自动重试。"
        }
        #if targetEnvironment(simulator)
        model.simulatedSession = interactive
        #endif
        return model
    }

    static func previewAutoSelection(_ scenario: String) -> WatchModel {
        let model = WatchModel(loadPairing: false)
        #if targetEnvironment(simulator)
        model.simulatedNearbyMacs = true
        #endif
        let allRecords = [
            WatchPairedMac(id: "preview-1", name: "工作室的 MacBook Pro", directHost: nil, keyData: Data(repeating: 1, count: 32)),
            WatchPairedMac(id: "preview-2", name: "书房 Mac mini", directHost: nil, keyData: Data(repeating: 2, count: 32)),
            WatchPairedMac(id: "preview-3", name: "会议室 iMac", directHost: nil, keyData: Data(repeating: 3, count: 32))
        ]
        let records: [WatchPairedMac]
        switch scenario {
        case "single": records = [allRecords[1]]
        case "multiple": records = Array(allRecords.prefix(2))
        default: records = allRecords
        }
        let selected = records[scenario == "switched" ? 2 : 0]
        model.pairedMacs = records
        model.activeMacID = selected.id
        model.code = selected.pairingKey
        model.hasPaired = true
        model.macName = selected.name

        switch scenario {
        case "single":
            model.nearbyMacIDs = [records[0].id]
            model.phase = .idle
        case "multiple":
            model.nearbyMacIDs = Set(records.map(\.id))
            model.phase = .idle
        case "switched":
            model.nearbyMacIDs = [records[0].id, records[1].id]
            model.phase = .idle
        default:
            model.nearbyMacIDs = [records[1].id, records[2].id]
            model.phase = .idle
        }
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
            var records = pairedMacs
            let matchingIndex: Int? = {
                if let directHost,
                   let index = records.firstIndex(where: { $0.directHost == directHost }) {
                    return index
                }
                let sameName = records.indices.filter {
                    records[$0].name.localizedCaseInsensitiveCompare(mac) == .orderedSame
                }
                if sameName.count == 1 { return sameName.first }
                return sameName.first { records[$0].directHost == nil || directHost == nil }
            }()
            let id = matchingIndex.map { records[$0].id } ?? UUID().uuidString
            let record = WatchPairedMac(id: id, name: mac, directHost: directHost, keyData: key.value)
            if let matchingIndex {
                records[matchingIndex] = record
            } else {
                records.append(record)
            }
            try WatchPairingStore.save(records)
            try? PairingKeychain.remove()
            canUseKeychain = true
            pairedMacs = records
            activate(record, persistSelection: true)
            phase = .idle
            detail = nil
        } catch {
            phase = .failure
            detail = "无法保存连接信息。请解锁手表后重试。"
        }
    }

    func forget() {
        guard let activeMacID else { return }
        removePairedMac(activeMacID)
    }

    func removePairedMac(_ id: String) {
        guard !active, pairedMacs.contains(where: { $0.id == id }) else { return }
        #if DEBUG && targetEnvironment(simulator)
        if simulatedSession {
            pairedMacs.removeAll { $0.id == id }
            nearbyMacIDs.remove(id)
            if activeMacID == id {
                activeMacID = nil
                if let first = pairedMacs.first { selectMac(first.id) }
                else { clearActiveMac() }
            }
            return
        }
        #endif
        do {
            let records = pairedMacs.filter { $0.id != id }
            try WatchPairingStore.save(records)
            pairedMacs = records
            nearbyMacIDs.remove(id)
            if activeMacID == id {
                if let next = records.first { selectMac(next.id) }
                else { clearActiveMac() }
            }
            detail = nil
        } catch {
            phase = .failure
            detail = "无法移除这台 Mac。请解锁手表后重试。"
        }
    }

    func selectMac(_ id: String) {
        guard !active, let record = pairedMacs.first(where: { $0.id == id }) else { return }
        activate(record, persistSelection: true)
        phase = .idle
        detail = nil
    }

    func startPairedMacDiscovery() {
        guard !active, !pairedMacs.isEmpty else { return }
        #if DEBUG && targetEnvironment(simulator)
        if simulatedNearbyMacs { return }
        #endif
        stopPairedMacDiscovery()

        let browser = NWBrowser(for: .bonjour(type: AudioWire.serviceType, domain: "local."), using: .tcp)
        pairedMacBrowser = browser
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            MainActor.assumeIsolated {
                guard let self, let browser, self.pairedMacBrowser === browser else { return }
                if case .failed = state { self.nearbyMacIDs = [] }
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            MainActor.assumeIsolated {
                guard let self, let browser, self.pairedMacBrowser === browser else { return }
                self.nearbyMacIDs = Set(results.compactMap { result in
                    guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                    return self.pairedMacs.first { $0.pairingKey?.serviceName == name }?.id
                })
            }
        }
        browser.start(queue: .main)
    }

    func stopPairedMacDiscovery() {
        let browser = pairedMacBrowser
        pairedMacBrowser = nil
        browser?.cancel()
    }

    private func activate(_ record: WatchPairedMac, persistSelection: Bool) {
        guard let key = record.pairingKey else { return }
        code = key
        activeMacID = record.id
        hasPaired = true
        macName = record.name
        directHost = record.directHost
        phase = .idle
        if persistSelection {
            UserDefaults.standard.set(record.id, forKey: "activePairedMacID")
        }
        UserDefaults.standard.set(record.name, forKey: "pairedMac")
        UserDefaults.standard.set(record.directHost, forKey: "pairedMacAddress")
    }

    private func clearActiveMac() {
        code = nil
        activeMacID = nil
        hasPaired = false
        macName = nil
        directHost = nil
        UserDefaults.standard.removeObject(forKey: "activePairedMacID")
        UserDefaults.standard.removeObject(forKey: "pairedMac")
        UserDefaults.standard.removeObject(forKey: "pairedMacAddress")
        phase = .unpaired
        detail = nil
    }

    private func updateActiveMacName(_ name: String) {
        macName = name
        UserDefaults.standard.set(name, forKey: "pairedMac")
        guard let activeMacID,
              let index = pairedMacs.firstIndex(where: { $0.id == activeMacID }) else { return }
        var records = pairedMacs
        records[index].name = name
        pairedMacs = records
        try? WatchPairingStore.save(records)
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
        endpoint = nil
        discoveredPairedEndpoints.removeAll()
        nearbyMacIDs = []
        preferredMacID = pairedMacs.first(where: { $0.keyData == code.value })?.id ?? activeMacID
        selectionResolved = false
        selectionResolutionWork?.cancel()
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
                var found: [String: NWEndpoint] = [:]
                for result in results {
                    guard case .service(let name, _, _, _) = result.endpoint else { continue }
                    let device = self.pairedMacs.first { device in
                        guard let key = device.pairingKey else { return false }
                        return key.serviceName == name
                    }
                    guard let device else { continue }
                    found[device.id] = result.endpoint
                }
                self.discoveredPairedEndpoints = found
                if self.selectionResolved {
                    self.resolveNearbyTarget(reconnecting: self.phase == .reconnecting)
                }
            }
        }
        browser.start(queue: .main)
        let selectionWork = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.resolveNearbyTarget(reconnecting: reconnecting)
            }
        }
        selectionResolutionWork = selectionWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: selectionWork)
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func resolveNearbyTarget(reconnecting: Bool) {
        guard link == nil else { return }
        selectionResolved = true
        selectionResolutionWork?.cancel()
        selectionResolutionWork = nil

        let available = pairedMacs.compactMap { device -> (WatchPairedMac, NWEndpoint)? in
            guard let endpoint = discoveredPairedEndpoints[device.id] else { return nil }
            return (device, endpoint)
        }

        let chosen: (WatchPairedMac, NWEndpoint)
        nearbyMacIDs = Set(available.map { $0.0.id })
        if available.count == 1 {
            chosen = available[0]
        } else if available.count > 1 {
            guard let preferredMacID,
                  let preferred = available.first(where: { $0.0.id == preferredMacID }) else {
                selectionRequestID += 1
                finish(.idle, preserveNearbyMacIDs: true)
                return
            }
            chosen = preferred
        } else {
            // Bonjour may be unavailable even when the saved direct address still works.
            endpoint = nil
            phase = reconnecting ? .reconnecting : .connecting
            tryConnect()
            return
        }

        let (device, discoveredEndpoint) = chosen
        if activeMacID != device.id {
            activate(device, persistSelection: true)
            preferredMacID = device.id
        }
        self.endpoint = discoveredEndpoint
        phase = reconnecting ? .reconnecting : .connecting
        tryConnect()
    }

    private var now: UInt64 { DispatchTime.now().uptimeNanoseconds }
    private let second: UInt64 = 1_000_000_000

    private func tryConnect() {
        guard selectionResolved, link == nil, now >= retryAfter, let code else { return }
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
            updateActiveMacName(name)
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
        if selectionResolved { resolveNearbyTarget(reconnecting: true) }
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

    private func closeNetwork(reportStop: Bool, preserveNearbyMacIDs: Bool = false) {
        timer?.invalidate()
        timer = nil
        selectionResolutionWork?.cancel()
        selectionResolutionWork = nil
        selectionResolved = false
        discoveredPairedEndpoints.removeAll()
        if !preserveNearbyMacIDs { nearbyMacIDs = [] }
        preferredMacID = nil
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

    private func finish(_ phase: Phase, message: String? = nil, reportStop: Bool = false,
                        preserveNearbyMacIDs: Bool = false) {
        generation = UUID()
        capture.stop()
        capturing = false
        closeNetwork(reportStop: reportStop, preserveNearbyMacIDs: preserveNearbyMacIDs)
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
