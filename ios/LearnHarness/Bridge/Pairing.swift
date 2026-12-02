import CryptoKit
import Foundation
import Security

/// A Mac this iPad trusts: where to find its bridge, the shared token, and the
/// SHA-256 of its certificate (pinned; the Mac's certificate is self-signed).
struct Pairing: Codable, Equatable {
    var name: String
    /// Bonjour service name, preferred because it survives IP address changes.
    var serviceName: String?
    /// Fallback address for networks that block Bonjour.
    var host: String?
    var port: UInt16
    var token: String
    var fingerprint: String
}

/// Pairing codes are 20 Crockford base32 characters: a 12-character token
/// followed by the first 8 characters of the certificate fingerprint, so a
/// typed code also authenticates the Mac on first contact.
enum PairingCode {
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    struct Parts: Equatable {
        let token: String
        let fingerprintCheck: String
    }

    static func parse(_ raw: String) -> Parts? {
        var chars: [Character] = []
        for c in raw.uppercased() {
            switch c {
            case "-", " ", "\t", "\n": continue
            case "O": chars.append("0")
            case "I", "L": chars.append("1")
            default:
                guard alphabet.contains(c) else { return nil }
                chars.append(c)
            }
        }
        guard chars.count == 20 else { return nil }
        return Parts(token: String(chars[0..<12]), fingerprintCheck: String(chars[12..<20]))
    }

    /// Same bit order as `crockford()` in the Mac bridge (lh-bridge.mjs).
    static func encode(_ bytes: Data, length: Int) -> String {
        var out = ""
        var value: UInt32 = 0
        var bits = 0
        for byte in bytes {
            value = (value << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                out.append(alphabet[Int((value >> UInt32(bits - 5)) & 31)])
                bits -= 5
                if out.count == length { return out }
            }
            value &= (1 << UInt32(bits)) - 1
        }
        if bits > 0 { out.append(alphabet[Int((value << UInt32(5 - bits)) & 31)]) }
        return String(out.prefix(length))
    }

    static func fingerprintCheck(hex: String) -> String? {
        guard let data = Data(hex: hex) else { return nil }
        return encode(data, length: 8)
    }
}

/// A pairing link (`lharness://pair?...`) as printed and QR-encoded by the Mac bridge.
struct PairingLink {
    let pairing: Pairing

    init?(url: URL) {
        guard url.scheme == "lharness", url.host == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ key: String) -> String? { items.first { $0.name == key }?.value.flatMap { $0.isEmpty ? nil : $0 } }
        guard let code = value("code").flatMap(PairingCode.parse),
              let fp = value("fp")?.lowercased(), fp.count == 64,
              PairingCode.fingerprintCheck(hex: fp) == code.fingerprintCheck,
              let port = value("port").flatMap(UInt16.init) else { return nil }
        pairing = Pairing(name: value("name") ?? "Mac", serviceName: value("svc"), host: value("host"),
                          port: port, token: code.token, fingerprint: fp)
    }
}

enum PairingStore {
    private static let service = "local.learnharness.ipad.pairing"
    private static let account = "current"

    static func load() -> Pairing? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account,
                                    kSecReturnData as String: true]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(Pairing.self, from: data)
    }

    static func save(_ pairing: Pairing) {
        guard let data = try? JSONEncoder().encode(pairing) else { return }
        clear()
        let attributes: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                         kSecAttrService as String: service,
                                         kSecAttrAccount as String: account,
                                         kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                                         kSecValueData as String: data]
        SecItemAdd(attributes as CFDictionary, nil)
    }

    static func clear() {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
    }
}

extension Data {
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }

    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
