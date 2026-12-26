import CryptoKit
import Foundation
import Security
import SignalKit

/// The database's key and its salt, stored as one. As in Signal, it needs one unlock since the iPhone started and no
/// passcode, so that the extension can read it while the iPhone is locked.
struct DeviceKey: KeychainKey {
    static let service = "Mirage.Store"
    static let accessible = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
    static let length = CipherDatabase.secretLength
    let account: String
    var group: String?
    var copy: Copy = { SecItemCopyMatching($0, $1) }
    var add: Add = { SecItemAdd($0, nil) }

    static func random() -> SymmetricKey { SymmetricKey(size: SymmetricKeySize(bitCount: length * 8)) }
}

/// The key of Builds 1 to 14, for moving what it opens. It can only be read while the iPhone is unlocked.
struct LegacyDeviceKey: KeychainKey {
    static let service = "Mirage.Vault"
    static let accessible = kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly as String
    static let length = 32
    let account: String
    var group: String? { nil }
    var copy: Copy = { SecItemCopyMatching($0, $1) }
    var add: Add = { SecItemAdd($0, nil) }
}

/// A key in the Keychain, one for each store.
protocol KeychainKey: Sendable {
    // Tests stand in for a locked iPhone, and for one without a passcode.
    typealias Copy = @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>) -> OSStatus
    typealias Add = @Sendable (CFDictionary) -> OSStatus

    static var service: String { get }
    static var accessible: String { get }
    static var length: Int { get }
    var account: String { get }
    /// Nil if only this app can read it.
    var group: String? { get }
    var copy: Copy { get }
    var add: Add { get }
}

extension KeychainKey {
    private var query: [CFString: Any] {
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
                                      kSecAttrService: Self.service,
                                      kSecAttrAccount: account]
        query[kSecAttrAccessGroup] = group
        return query
    }

    /// Nil only if the Keychain says that there is none. Any other answer throws: while the iPhone is locked,
    /// or before its first unlock, the key can be there without being readable.
    func load() throws -> SymmetricKey? {
        var request = query
        request[kSecReturnData] = true
        var item: CFTypeRef?
        let status = copy(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = item as? Data, bytes.count == Self.length else {
            throw CocoaError(.fileReadNoPermission)
        }
        return SymmetricKey(data: bytes)
    }

    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CocoaError(.fileWriteNoPermission) }
    }

    func rollbackCreation() { try? delete() }

    /// Throws if there is a key already, or if the Keychain can't store one now.
    func create(_ key: SymmetricKey) throws {
        var attributes = query
        attributes[kSecAttrAccessible] = Self.accessible
        attributes[kSecValueData] = key.withUnsafeBytes { Data($0) }
        guard add(attributes as CFDictionary) == errSecSuccess else {
            throw CocoaError(.fileWriteNoPermission)
        }
    }
}
