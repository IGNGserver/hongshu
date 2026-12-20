import Foundation
import Security

@MainActor
struct DeviceVault: CredentialVault {
    private let files = FileManager.default

    private var directory: URL {
        get throws {
            let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                        appropriateFor: nil, create: true)
            var url = support.appendingPathComponent("HongshuReader", isDirectory: true)
            try files.createDirectory(at: url, withIntermediateDirectories: true,
                                      attributes: [.protectionKey: FileProtectionType.complete])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
            return url
        }
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "Hongshu") + ".viewer",
         kSecAttrAccount as String: "current",
         kSecAttrSynchronizable as String: false]
    }

    func load() throws -> ViewerIdentity? {
        var search = query
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        if status == errSecInteractionNotAllowed || status == errSecNotAvailable { throw HubError.locked }
        let marker = try directory.appendingPathComponent("installation")
        guard status != errSecItemNotFound else {
            // After re-signing the private access group can change. Never carry the
            // old installation's cache into a new Keychain identity.
            if files.fileExists(atPath: marker.path) { try erase() }
            return nil
        }
        guard status == errSecSuccess, let bytes = result as? Data,
              let identity = try? JSONDecoder().decode(ViewerIdentity.self, from: bytes) else {
            throw HubError.storage
        }
        guard files.fileExists(atPath: marker.path),
              try Data(contentsOf: marker) == Data(identity.installation.uuidString.utf8) else {
            // Keychain entries can outlive an uninstall. An unpaired entry grants no access.
            try erase()
            return nil
        }
        return identity
    }

    func save(_ identity: ViewerIdentity) throws {
        let marker = try directory.appendingPathComponent("installation")
        try Data(identity.installation.uuidString.utf8).write(to: marker, options: [.atomic, .completeFileProtection])
        var item = query
        item[kSecValueData as String] = try JSONEncoder().encode(identity)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw HubError.storage }
    }

    func database(for identity: ViewerIdentity) throws -> URL {
        let url = try directory.appendingPathComponent(identity.installation.uuidString + ".sqlite")
        if !files.fileExists(atPath: url.path) {
            try Data().write(to: url, options: [.completeFileProtection, .withoutOverwriting])
        }
        try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        return url
    }

    func erase() throws {
        // Remove both halves even if one fails. A surviving half cannot restore the session.
        let status = SecItemDelete(query as CFDictionary)
        try files.removeItem(at: directory)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw HubError.storage }
    }
}
