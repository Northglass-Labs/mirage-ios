import CryptoKit
import Foundation
import Security

struct DeviceKey: Sendable {
    let account: String
    // Tests stand in for a locked iPhone, and for one without a passcode.
    var copy: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>) -> OSStatus = { SecItemCopyMatching($0, $1) }
    var add: @Sendable (CFDictionary) -> OSStatus = { SecItemAdd($0, nil) }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: "Mirage.Vault",
         kSecAttrAccount: account]
    }

    /// Nil only if the Keychain says that there is none. Any other answer throws: while the iPhone is locked,
    /// or before its first unlock, the key can be there without being readable.
    func load() throws -> SymmetricKey? {
        var request = query
        request[kSecReturnData] = true
        var item: CFTypeRef?
        let status = copy(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = item as? Data, bytes.count == 32 else {
            throw CocoaError(.fileReadNoPermission)
        }
        return SymmetricKey(data: bytes)
    }

    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CocoaError(.fileWriteNoPermission) }
    }

    func rollbackCreation() { try? delete() }

    /// Throws if there is a key already, if the iPhone is locked, or if it has no passcode.
    func create(_ key: SymmetricKey) throws {
        var attributes = query
        attributes[kSecAttrAccessible] = kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
        attributes[kSecValueData] = key.withUnsafeBytes { Data($0) }
        guard add(attributes as CFDictionary) == errSecSuccess else {
            throw CocoaError(.fileWriteNoPermission)
        }
    }
}
