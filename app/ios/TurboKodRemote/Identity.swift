import CryptoKit
import Foundation
import NIOSSH
import Security

/// This phone's SSH key: a P-256 key in the Secure Enclave, so the private
/// half never leaves the device (a software key in the keychain where there
/// is no enclave, i.e. the simulator). The user adds `publicKeyLine` to the
/// Mac's `~/.ssh/authorized_keys` once.
enum Identity {
    private static let account = "ssh-identity"
    private static let service = "net.kodare.turbokod.remote"

    static func privateKey() throws -> NIOSSHPrivateKey {
        if SecureEnclave.isAvailable {
            if let data = load() {
                return NIOSSHPrivateKey(secureEnclaveP256Key: try SecureEnclave.P256.Signing.PrivateKey(
                    dataRepresentation: data))
            }
            let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, nil)!
            let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
            store(key.dataRepresentation)
            return NIOSSHPrivateKey(secureEnclaveP256Key: key)
        }
        if let data = load() {
            return NIOSSHPrivateKey(p256Key: try P256.Signing.PrivateKey(rawRepresentation: data))
        }
        let key = P256.Signing.PrivateKey()
        store(key.rawRepresentation)
        return NIOSSHPrivateKey(p256Key: key)
    }

    /// The line for `authorized_keys`.
    static func publicKeyLine() -> String {
        guard let key = try? privateKey() else { return "" }
        return String(openSSHPublicKey: key.publicKey) + " turbokod-ios"
    }

    private static func load() -> Data? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    private static func store(_ data: Data) {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]
        SecItemDelete(q as CFDictionary)
        SecItemAdd(q as CFDictionary, nil)
    }
}

/// Host keys trusted on first use, by `host:port`.
enum KnownHosts {
    private static let key = "knownHosts"

    static func get(_ hostPort: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: String])?[hostPort]
    }

    static func set(_ hostPort: String, _ openSSHKey: String) {
        var all = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
        all[hostPort] = normalized(openSSHKey)
        UserDefaults.standard.set(all, forKey: key)
    }

    /// `<type> <base64>`, without the comment a `.pub` file adds.
    static func normalized(_ openSSHKey: String) -> String {
        openSSHKey.split(separator: " ").prefix(2).joined(separator: " ")
    }

    /// `SHA256:…` as `ssh-keygen -lf` prints it.
    static func fingerprint(_ openSSHKey: String) -> String {
        let parts = openSSHKey.split(separator: " ")
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return "?" }
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }
}
