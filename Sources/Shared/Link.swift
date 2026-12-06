import Foundation
import Network

// All connection callbacks and public methods run on the main queue.
final class Link {
    private let connection: NWConnection
    private var nextSequence: UInt32 = 0
    private var expectedSequence: UInt32 = 0
    private var ended = false
    private var didBecomeReady = false
    private let waitForInitialConnectivity: Bool

    var onReady: (() -> Void)?
    var onWaiting: ((NWError) -> Void)?
    var onFrame: ((AudioWire.Frame) -> Void)?
    var onEnd: ((NWError?) -> Void)?

    init(_ connection: NWConnection, waitForInitialConnectivity: Bool = false) {
        self.connection = connection
        self.waitForInitialConnectivity = waitForInitialConnectivity
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.ended else { return }
            switch state {
            case .ready where !self.didBecomeReady:
                self.didBecomeReady = true
                self.onReady?()
                self.readHeader()
            case .waiting(let error) where self.waitForInitialConnectivity && !self.didBecomeReady:
                // Pairing has its own deadline and can wait for service resolution.
                self.onWaiting?(error)
            case .failed(let error), .waiting(let error):
                self.finish(error)
            case .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        connection.start(queue: .main)
    }

    func send(_ kind: AudioWire.Kind, body: Data = Data(),
              timestamp: UInt64 = DispatchTime.now().uptimeNanoseconds,
              completion: (() -> Void)? = nil) {
        guard !ended else { return }
        let frame = AudioWire.Frame(kind: kind, sequence: nextSequence, timestamp: timestamp, body: body)
        nextSequence &+= 1
        connection.send(content: frame.encoded, completion: .contentProcessed { [weak self] error in
            guard let self, !self.ended else { return }
            if let error {
                self.finish(error)
            } else {
                completion?()
            }
        })
    }

    func cancel() {
        finish(nil, notify: false)
    }

    private func finish(_ error: NWError?, notify: Bool = true) {
        guard !ended else { return }
        ended = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        if notify { onEnd?(error) }
        onReady = nil
        onWaiting = nil
        onFrame = nil
        onEnd = nil
    }

    private func readHeader() {
        guard !ended else { return }
        connection.receive(minimumIncompleteLength: AudioWire.headerSize, maximumLength: AudioWire.headerSize) {
            [weak self] data, _, _, error in
            guard let self, !self.ended else { return }
            guard error == nil, let data, let (kind, length, sequence, timestamp) = AudioWire.Frame.parseHeader(data),
                  sequence == self.expectedSequence else {
                self.finish(error)
                return
            }
            self.expectedSequence &+= 1
            if length == 0 {
                self.deliver(kind, sequence, timestamp, Data())
                return
            }
            self.connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, _, error in
                guard let self, !self.ended else { return }
                guard error == nil, let data, data.count == length else {
                    self.finish(error)
                    return
                }
                self.deliver(kind, sequence, timestamp, data)
            }
        }
    }

    private func deliver(_ kind: AudioWire.Kind, _ sequence: UInt32, _ timestamp: UInt64, _ data: Data) {
        onFrame?(AudioWire.Frame(kind: kind, sequence: sequence, timestamp: timestamp, body: data))
        readHeader()
    }
}

enum LinkText {
    static func encoded(_ name: String) -> Data {
        var bytes = Data()
        for character in name {
            let encoded = Data(String(character).utf8)
            if bytes.count + encoded.count > 128 { break }
            bytes.append(encoded)
        }
        return bytes.isEmpty ? Data("WristMic".utf8) : bytes
    }

    static func decoded(_ data: Data) -> String? {
        guard let name = String(data: data, encoding: .utf8),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return name
    }
}
