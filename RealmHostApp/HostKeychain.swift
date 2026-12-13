import Foundation
import Security

@MainActor enum HostKeychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.acwilan.RealmHostApp",
        kSecAttrAccount as String: "management-connection",
        kSecAttrSynchronizable as String: false
    ]

    static func load() throws -> HostCredentials? {
        var result: CFTypeRef?
        var lookup = query
        lookup[kSecReturnData as String] = true
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data else { throw HostAPIError.input("The saved connection could not be read.") }
        return try JSONDecoder().decode(HostCredentials.self, from: data)
    }

    static func save(_ credentials: HostCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        guard status == errSecItemNotFound else { return try check(status) }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        try check(SecItemAdd(item as CFDictionary, nil))
    }

    static func forget() throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw HostAPIError.input("The device Keychain could not complete the operation (\(status)).")
        }
    }
}
