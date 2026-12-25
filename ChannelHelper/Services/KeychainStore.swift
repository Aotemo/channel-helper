import Foundation
import Security

public enum KeychainError: LocalizedError {
    case unexpectedStatus(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "Keychain 错误 (\(status)): \(message)"
            }
            return "Keychain 错误 (OSStatus \(status))"
        }
    }
}

public enum KeychainStore {
    public static let tunnelService = "com.channelhelper.ssh-password"
    public static let syncService = "com.channelhelper.sync-password"
    public static let piBridgeService = "com.channelhelper.pi-bridge-password"
    public static let piBridgeWindowsService = "com.channelhelper.pi-bridge-windows-password"

    public static func save(
        password: String,
        for itemID: UUID,
        service: String = tunnelService
    ) throws {
        let account = itemID.uuidString
        let data = Data(password.utf8)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(addStatus)
            }
            return
        }

        throw KeychainError.unexpectedStatus(updateStatus)
    }

    public static func load(for itemID: UUID, service: String = tunnelService) -> String? {
        try? loadResult(for: itemID, service: service).get()
    }

    public static func loadResult(
        for itemID: UUID,
        service: String = tunnelService
    ) -> Result<String?, KeychainError> {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: itemID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return .success(nil)
        }
        guard status == errSecSuccess else {
            return .failure(.unexpectedStatus(status))
        }
        guard let data = item as? Data, let password = String(data: data, encoding: .utf8) else {
            return .success(nil)
        }
        return .success(password)
    }

    public static func delete(for itemID: UUID, service: String = tunnelService) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: itemID.uuidString
        ]
        SecItemDelete(query as CFDictionary)
    }
}
