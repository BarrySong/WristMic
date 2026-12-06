import AppKit
import Foundation
import SwiftUI

@MainActor
final class MacModel: ObservableObject {
    @Published private(set) var state: Receiver.State = .unpaired
    @Published private(set) var driverPresent = false
    @Published private(set) var defaultInput = false
    @Published private(set) var level = 0.0
    @Published private(set) var paired = false
    @Published private(set) var pairingRecoveryNeeded = false
    @Published private(set) var recoveringPairing = false
    @Published var pairingText = ""
    @Published private(set) var pairingRequest: PairingSession.Request?
    @Published private(set) var pairingAvailable = false
    @Published private(set) var awaitingWatch = false
    @Published private(set) var macAddresses: [String] = []
    @Published private(set) var pairedWatchName: String?
    var showPairingRequest: (() -> Void)?
    #if DEBUG
    private var isPreview = false
    #endif
    private var pinAttempts = 0
    private let macName = Host.current().localizedName ?? "Mac"
    @Published var error: String?
    private var driver = DriverClient()
    private var refreshTimer: Timer?
    private var lastMeterUpdate: UInt64 = 0
    private var lastDriverFailure: UInt64 = 0
    private(set) var hasStarted = false

    private lazy var receiver = Receiver(name: macName,
        onState: { [weak self] state in self?.state = state },
        onAudio: { [weak self] data in self?.receiveAudio(data) },
        onClear: { [weak self] in self?.clearAudio() })

    private lazy var pairingServer: PairingServer = {
        let server = PairingServer(name: macName)
        server.onRequest = { [weak self] request in
            guard let self else { return }
            self.pairingText = ""
            self.pinAttempts = 0
            self.awaitingWatch = false
            self.pairingRequest = request
            if request != nil {
                self.error = nil
                self.showPairingRequest?()
            }
        }
        server.onAvailability = { [weak self] ready in self?.pairingAvailable = ready }
        server.onComplete = { [weak self] key, request in self?.savePairing(key, watch: request.name) }
        return server
    }()

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        refreshDriver()
        do {
            if let key = try PairingKeychain.loadWithoutPrompt() {
                connectSavedPairing(key)
            } else {
                // A locked file-based keychain can also report an item as missing.
                pairingRecoveryNeeded = UserDefaults.standard.string(forKey: "pairedWatch") != nil
            }
        } catch {
            pairingRecoveryNeeded = true
        }
        startDiscovery()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshDriver() }
        }
        refreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func recoverPairing() {
        guard pairingRecoveryNeeded, !recoveringPairing, pairingRequest == nil else { return }
        recoveringPairing = true
        error = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try PairingKeychain.load() }
            DispatchQueue.main.async { [weak self] in
                self?.finishRecoveringPairing(result)
            }
        }
    }

    private func finishRecoveringPairing(_ result: Result<PairingKey?, Error>) {
        recoveringPairing = false
        switch result {
        case .success(let key?):
            connectSavedPairing(key)
        case .success(nil):
            pairingRecoveryNeeded = false
            error = "未找到已保存的配对信息，请在手表上重新连接。"
        case .failure:
            error = "未能恢复配对。请允许访问登录钥匙串后重试。"
        }
    }

    private func connectSavedPairing(_ key: PairingKey) {
        paired = true
        pairingRecoveryNeeded = false
        pairedWatchName = UserDefaults.standard.string(forKey: "pairedWatch")
        receiver.configure(key)
    }

    func stop() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        receiver.stop()
        pairingServer.stop()
    }

    func startDiscovery() {
        guard hasStarted else { return }
        macAddresses = PairingServer.addresses()
        pairingServer.start()
    }

    func allowConnection() {
        guard let request = pairingRequest, !awaitingWatch, !recoveringPairing else { return }
        if let expected = request.pin {
            guard let pin = LocalPairing.pin(pairingText) else {
                error = "请输入手表上的 4 位数字。"
                return
            }
            if pin != expected {
                pinAttempts += 1
                pairingText = ""
                if pinAttempts >= 3 {
                    pairingServer.decline()
                    error = "验证码输错 3 次。请在手表上重新发起手动配对。"
                } else {
                    error = "验证码不一致，请核对手表上的数字。"
                }
                return
            }
        }
        error = nil
        awaitingWatch = true
        pairingServer.approve()
    }

    func declineConnection() {
        pairingServer.decline()
    }

    private func savePairing(_ key: PairingKey, watch: String) {
        do {
            try PairingKeychain.save(key)
            UserDefaults.standard.set(watch, forKey: "pairedWatch")
            connectSavedPairing(key)
            error = nil
            pairingServer.stop()
            pairingAvailable = false
            startDiscovery()
        } catch {
            self.error = "无法保存连接信息。请检查 Mac 钥匙串后重新连接。"
        }
    }

    func forget() {
        #if DEBUG
        guard !isPreview else { return }
        #endif
        do {
            try PairingKeychain.remove()
            pairingText = ""
            error = nil
            paired = false
            pairingRecoveryNeeded = false
            pairedWatchName = nil
            UserDefaults.standard.removeObject(forKey: "pairedWatch")
            receiver.configure(nil)
            startDiscovery()
        } catch {
            self.error = "无法删除配对信息。请解锁钥匙串后重试。"
        }
    }

    func selectDefault() {
        #if DEBUG
        if isPreview {
            defaultInput = true
            return
        }
        #endif
        error = nil
        refreshDriver()
        guard driver.makeDefault() else {
            error = "无法设为默认输入。请在「系统设置 → 声音 → 输入」中手动选择 WristMicMac。"
            return
        }
        refreshDriver()
    }

    func refreshDriver() {
        driver.refresh()
        let healthy = lastDriverFailure == 0 || DispatchTime.now().uptimeNanoseconds - lastDriverFailure > 2_000_000_000
        driverPresent = driver.available && healthy
        defaultInput = driver.isDefault
        receiver.setDriverAvailable(driverPresent)
    }

    private func receiveAudio(_ data: Data) {
        if driverPresent, !driver.send(data) {
            lastDriverFailure = DispatchTime.now().uptimeNanoseconds
            refreshDriver()
        }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now - lastMeterUpdate > 70_000_000 else { return }
        lastMeterUpdate = now
        let rms = data.withUnsafeBytes { raw -> Double in
            var sum = 0.0
            let count = raw.count / 2
            for index in 0..<count {
                let pcm = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
                let sample = Double(pcm) / 32768
                sum += sample * sample
            }
            return sqrt(sum / Double(max(1, count)))
        }
        level = rms > 0 ? min(1, max(0, (20 * log10(rms) + 55) / 55)) : 0
    }

    private func clearAudio() {
        driver.send(Data())
        level = 0
    }

    #if DEBUG
    static func preview(paired: Bool = false) -> MacModel {
        let model = MacModel()
        model.isPreview = true
        model.pairingAvailable = true
        model.driverPresent = true
        model.paired = paired
        if paired {
            model.pairedWatchName = "Apple Watch"
            model.state = .waiting
            model.defaultInput = true
        }
        return model
    }
    #endif

    var driverInstalled: Bool {
        FileManager.default.fileExists(atPath: "/Library/Audio/Plug-Ins/HAL/WristMicAudio.driver")
    }
}
