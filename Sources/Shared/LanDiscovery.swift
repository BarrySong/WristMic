import Darwin
import Foundation
import Network

struct LanInterface: Hashable {
    let address: UInt32
    let mask: UInt32

    var host: String { Self.host(address) }

    var neighbors: [UInt32] {
        let base = address & mask
        let last = base | ~mask
        guard base < last, last - base >= 2 else { return [] }

        // Keep a search within the local subnet and at most one /24 window.
        let window = address & 0xFFFFFF00
        let start = max(base + 1, window)
        let end = min(last - 1, window | 255)
        guard start <= end else { return [] }
        return (start...end).filter { $0 != address }
    }

    static func host(_ address: UInt32) -> String {
        [24, 16, 8, 0].map { String((address >> $0) & 255) }.joined(separator: ".")
    }

    static func matchingAddress(in candidates: [String], interfaces: [Self]) -> String? {
        candidates.first { candidate in
            guard let address = IPv4Address(candidate) else { return false }
            let value = address.rawValue.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            return interfaces.contains {
                let base = $0.address & $0.mask
                let last = base | ~$0.mask
                return value > base && value < last && value != $0.address
            }
        }
    }

    static func active() -> [Self] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var devices = Set<Self>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor?.pointee {
            cursor = entry.ifa_next
            guard let address = entry.ifa_addr, let mask = entry.ifa_netmask,
                  address.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_UP | IFF_RUNNING | IFF_LOOPBACK | IFF_POINTOPOINT) == UInt32(IFF_UP | IFF_RUNNING),
                  String(cString: entry.ifa_name).hasPrefix("en") else { continue }
            let rawAddress = ipv4(address)
            let rawMask = ipv4(mask)
            guard rawMask != 0, LocalPairing.address(host(rawAddress)) != nil else { continue }
            devices.insert(Self(address: rawAddress, mask: rawMask))
        }
        return devices.sorted { $0.address < $1.address }
    }

    private static func ipv4(_ pointer: UnsafePointer<sockaddr>) -> UInt32 {
        pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
            UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
        }
    }
}

enum LanDiscovery {
    static let identifierKey = "wristmic-id"
    static let addressesKey = "wristmic-ipv4"
    private static let magic = Data("WristMic discovery 1\n".utf8)
    private static let nonceSize = 12
    private static let idSize = 36

    struct Device: Equatable {
        let id: UUID
        let name: String
        let host: String
    }

    static func query() -> Data {
        var random = SystemRandomNumberGenerator()
        return magic + Data((0..<nonceSize).map { _ in UInt8.random(in: .min ... .max, using: &random) })
    }

    static func response(for query: Data, id: UUID, name: String) -> Data? {
        guard query.count == magic.count + nonceSize, query.starts(with: magic) else { return nil }
        return query + Data(id.uuidString.utf8) + LinkText.encoded(name)
    }

    static func parse(_ response: Data, for query: Data, host: String) -> Device? {
        let extra = response.count - query.count
        guard (idSize + 1...idSize + 128).contains(extra), response.starts(with: query),
              let text = String(data: response.dropFirst(query.count).prefix(idSize), encoding: .utf8),
              let id = UUID(uuidString: text),
              let name = LinkText.decoded(Data(response.dropFirst(query.count + idSize))) else { return nil }
        return Device(id: id, name: name, host: host)
    }
}

// Only sends the application's discovery datagram, to one UDP port on
// neighbors of an active local interface. At most 24 probes are in flight.
final class LanScan {
    struct Target {
        let host: String
        let source: String
    }

    private let targets: [Target]
    private let port: NWEndpoint.Port
    private let query = LanDiscovery.query()
    private let onDevice: (LanDiscovery.Device) -> Void
    private let onFinish: () -> Void
    private var inFlight: [Int: NWConnection] = [:]
    private var next = 0
    private var ended = false

    init(targets: [Target], port: NWEndpoint.Port = LocalPairing.port,
         onDevice: @escaping (LanDiscovery.Device) -> Void, onFinish: @escaping () -> Void) {
        self.targets = targets
        self.port = port
        self.onDevice = onDevice
        self.onFinish = onFinish
    }

    static func localTargets(_ interfaces: [LanInterface]) -> [Target] {
        var seen = Set<UInt32>()
        return interfaces.flatMap { local in
            local.neighbors.compactMap { neighbor in
                guard seen.insert(neighbor).inserted else { return nil }
                return Target(host: LanInterface.host(neighbor), source: local.host)
            }
        }
    }

    func start() {
        fill()
    }

    func cancel() {
        ended = true
        for connection in inFlight.values { connection.cancel() }
        inFlight.removeAll()
    }

    private func fill() {
        guard !ended else { return }
        while inFlight.count < 24, next < targets.count {
            let id = next
            next += 1
            probe(targets[id], id: id)
        }
        if inFlight.isEmpty {
            ended = true
            onFinish()
        }
    }

    private func probe(_ target: Target, id: Int) {
        let parameters = NWParameters.udp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(target.source), port: .any)
        parameters.prohibitedInterfaceTypes = [.cellular]
        parameters.preferNoProxies = true
        let connection = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: parameters)
        inFlight[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.inFlight[id] === connection else { return }
            switch state {
            case .ready:
                connection.stateUpdateHandler = nil
                connection.receiveMessage { [weak self, weak connection] data, _, _, _ in
                    guard let self, let connection, self.inFlight[id] === connection else { return }
                    if let data, let device = LanDiscovery.parse(data, for: self.query, host: target.host) {
                        self.onDevice(device)
                    }
                    self.finish(id)
                }
                connection.send(content: self.query, completion: .idempotent)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self, weak connection] in
                    guard let self, let connection, self.inFlight[id] === connection else { return }
                    connection.send(content: self.query, completion: .idempotent)
                }
            case .failed, .cancelled:
                self.finish(id)
            default:
                break
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.finish(id) }
    }

    private func finish(_ id: Int) {
        guard let connection = inFlight.removeValue(forKey: id) else { return }
        connection.cancel()
        fill()
    }
}
