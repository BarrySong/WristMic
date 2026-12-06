import AVFAudio
import Foundation

@MainActor
final class Capture {
    private var engine: AVAudioEngine?
    private var activated = false
    private var starting = false
    private var cancelledWhileStarting = false
    private var renewal: Task<Void, Never>?

    static func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    func start(maintainStreamingSession: Bool = false,
               onAudio: @escaping @Sendable (Data, UInt64) -> Void) async throws {
        guard !starting, !activated else { throw CaptureError.noInput }
        starting = true
        cancelledWhileStarting = false
        defer { starting = false }
        // Let a cancelled renewal finish deactivating before opening a new session.
        if let renewal { await renewal.value }
        renewal = nil
        let session = AVAudioSession.sharedInstance()
        do {
            guard !cancelledWhileStarting else { throw CancellationError() }
            try session.setCategory(.record, mode: .default)
            guard try await session.activate(options: []) else { throw CaptureError.noInput }
            activated = true
            guard !cancelledWhileStarting else { throw CancellationError() }
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let source = input.outputFormat(forBus: 0)
            guard source.sampleRate > 0, source.channelCount > 0,
                  let destination = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                                  sampleRate: Double(AudioWire.sampleRate),
                                                  channels: 1, interleaved: false),
                  let converter = AVAudioConverter(from: source, to: destination) else {
                throw CaptureError.noInput
            }
            converter.primeMethod = .none
            // The input tap owns these buffers and the converter. The main queue sees only copied PCM.
            let capacity = AVAudioFrameCount(max(8192, ceil(8192 * destination.sampleRate / source.sampleRate) + 128))
            guard let output = AVAudioPCMBuffer(pcmFormat: destination, frameCapacity: capacity) else {
                throw CaptureError.noInput
            }
            input.installTap(onBus: 0, bufferSize: 1024, format: source) { buffer, _ in
                var supplied = false
                var error: NSError?
                output.frameLength = 0
                let status = converter.convert(to: output, error: &error) { _, inputStatus in
                    inputStatus.pointee = supplied ? .noDataNow : .haveData
                    if supplied { return nil }
                    supplied = true
                    return buffer
                }
                guard status != .error, output.frameLength > 0, let samples = output.int16ChannelData?[0] else { return }
                let size = Int(output.frameLength) * MemoryLayout<Int16>.size
                let timestamp = DispatchTime.now().uptimeNanoseconds
                for offset in stride(from: 0, to: size, by: AudioWire.maxPCMBytes) {
                    let count = min(AudioWire.maxPCMBytes, size - offset)
                    onAudio(Data(bytes: UnsafeRawPointer(samples).advanced(by: offset), count: count), timestamp)
                }
            }
            self.engine = engine
            engine.prepare()
            try engine.start()
            if maintainStreamingSession, ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26 {
                startSessionRenewal()
            }
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        renewal?.cancel()
        if starting { cancelledWhileStarting = true }
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            self.engine = nil
        }
        if activated {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            activated = false
        }
    }

    private func startSessionRenewal() {
        // FB24377808: on watchOS 26, active audio sessions may lose their
        // networking path after roughly 35 seconds. Renew only real capture.
        renewal = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(25))
                } catch {
                    return
                }
                guard let self, self.activated, self.engine?.isRunning == true else { return }
                let session = AVAudioSession.sharedInstance()
                do {
                    let active = try await session.activate(options: [])
                    if Task.isCancelled {
                        if active { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
                        return
                    }
                    self.traceRenewal(active ? "renewed" : "deferred by watchOS")
                } catch {
                    if Task.isCancelled { return }
                    self.traceRenewal("deferred by watchOS")
                }
            }
        }
    }

    private func traceRenewal(_ result: String) {
        #if DEBUG
        let line = "\(Date().timeIntervalSince1970) [WristMic audio] Capture session \(result)\n"
        FileHandle.standardOutput.write(Data(line.utf8))
        #endif
    }

    private enum CaptureError: Error { case noInput }
}
