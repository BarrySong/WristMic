import Foundation
import CryptoKit
import Network
import Security

enum AudioWire {
    static let version: UInt8 = 1
    static let serviceType = "_wristmic._tcp"
    static let directPort: NWEndpoint.Port = 49174
    static let sampleRate = 48_000
    static let maxPCMBytes = 7_680
    static let headerSize = 16

    enum Kind: UInt8 {
        case hello = 1, welcome, audio, stop, ping, pong, unavailable, inputReady
        case pairOffer = 20, pairAnswer, pairReveal, pairApprove
    }

    struct Frame {
        let kind: Kind
        let sequence: UInt32
        let timestamp: UInt64
        let body: Data

        var encoded: Data {
            var result = Data([AudioWire.version, kind.rawValue])
            result.appendInteger(UInt16(body.count))
            result.appendInteger(sequence)
            result.appendInteger(timestamp)
            result.append(body)
            return result
        }

        static func parseHeader(_ data: Data) -> (Kind, Int, UInt32, UInt64)? {
            guard data.count == AudioWire.headerSize, data[0] == AudioWire.version,
                  let kind = Kind(rawValue: data[1]) else { return nil }
            let count = Int(data.integer(at: 2, as: UInt16.self))
            switch kind {
            case .audio:
                guard count > 0, count <= AudioWire.maxPCMBytes, count.isMultiple(of: 2) else { return nil }
            case .hello, .welcome:
                guard (1...128).contains(count) else { return nil }
            case .pairOffer:
                guard count == 33 else { return nil }
            case .pairAnswer, .pairReveal:
                guard (49...176).contains(count) else { return nil }
            case .pairApprove:
                guard count == 32 else { return nil }
            case .stop, .ping, .pong, .unavailable, .inputReady:
                guard count == 0 else { return nil }
            }
            return (kind, count, data.integer(at: 4, as: UInt32.self), data.integer(at: 8, as: UInt64.self))
        }
    }
}

private extension Data {
    mutating func appendInteger<T: FixedWidthInteger>(_ value: T) {
        var bigEndian = value.bigEndian
        Swift.withUnsafeBytes(of: &bigEndian) { append(contentsOf: $0) }
    }

    func integer<T: FixedWidthInteger>(at offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}

struct PairingKey: Equatable, Sendable {
    let value: Data

    init?(stored value: Data) {
        if value.count == 32 {
            self.value = value
        } else {
            // Keep the original TLS identity for devices paired using the earlier build.
            let alphabet = Data("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
            guard value.count == 20, value.allSatisfy(alphabet.contains) else { return nil }
            self.value = value
        }
    }

    init(_ key: SymmetricKey) {
        value = key.withUnsafeBytes { Data($0) }
    }

    var supportsDirectConnection: Bool { value.count == 32 }

    private func derive(_ purpose: String, count: Int) -> Data {
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: value),
            salt: Data("WristMic v1".utf8), info: Data(purpose.utf8), outputByteCount: count
        )
        return key.withUnsafeBytes { Data($0) }
    }

    var serviceName: String {
        "WristMic-" + derive("Bonjour", count: 10).map { String(format: "%02x", $0) }.joined()
    }

    func parameters() -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        // IANA TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256.
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: 0xCCAC)!)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        let key = derive("TLS PSK", count: 32).withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data(serviceName.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, key as __DispatchData, identity as __DispatchData)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = false
        return parameters
    }
}

enum PairingKeychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.wristmic.pairing",
        kSecAttrAccount as String: "local-watch"
    ]

    #if os(macOS)
    // The existing file-based keychain can prompt to unlock a file even with UI disabled.
    // Search unlocked keychains only, then disable ACL prompts for the synchronous lookup.
    static func loadWithoutPrompt() throws -> PairingKey? {
        var searchList: CFArray?
        let listStatus = SecKeychainCopySearchList(&searchList)
        guard listStatus == errSecSuccess else { throw KeychainError(status: listStatus) }
        guard let keychains = searchList as? [SecKeychain] else { throw KeychainError(status: errSecDecode) }
        let unlocked = keychains.filter { keychain in
            var status: SecKeychainStatus = 0
            return SecKeychainGetStatus(keychain, &status) == errSecSuccess && (status & SecKeychainStatus(kSecUnlockStateStatus)) != 0
        }
        guard !unlocked.isEmpty else { throw KeychainError(status: errSecInteractionNotAllowed) }

        var previous = DarwinBoolean(false)
        let readStatus = SecKeychainGetUserInteractionAllowed(&previous)
        guard readStatus == errSecSuccess else { throw KeychainError(status: readStatus) }
        let disableStatus = SecKeychainSetUserInteractionAllowed(false)
        guard disableStatus == errSecSuccess else { throw KeychainError(status: disableStatus) }
        defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }

        var search = query
        search[kSecMatchSearchList as String] = unlocked
        return try load(matching: search)
    }
    #endif

    static func load() throws -> PairingKey? {
        try load(matching: query)
    }

    private static func load(matching search: [String: Any]) throws -> PairingKey? {
        var search = search
        search[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let code = PairingKey(stored: data) else {
            throw KeychainError(status: status == errSecSuccess ? errSecDecode : status)
        }
        return code
    }

    static func save(_ code: PairingKey) throws {
        let data = [kSecValueData as String: code.value]
        var status = SecItemUpdate(query as CFDictionary, data as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query.merging(data) { _, new in new }
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    struct KeychainError: Error { let status: OSStatus }
}
