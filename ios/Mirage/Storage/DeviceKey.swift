import CryptoKit
import Foundation
import Security

struct DeviceKey: Sendable {
    let account: String

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: "Mirage.Vault",
         kSecAttrAccount: account]
    }

    func load() throws -> SymmetricKey? {
        var request = query
        request[kSecReturnData] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = item as? Data, bytes.count == 32 else {
            throw CocoaError(.fileReadNoPermission)
        }
        return SymmetricKey(data: bytes)
    }

    func rollbackCreation() {
        SecItemDelete(query as CFDictionary)
    }

    func create(_ key: SymmetricKey) throws {
        var attributes = query
        attributes[kSecAttrAccessible] = kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
        attributes[kSecValueData] = key.withUnsafeBytes { Data($0) }
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
            throw CocoaError(.fileWriteNoPermission)
        }
    }
}
