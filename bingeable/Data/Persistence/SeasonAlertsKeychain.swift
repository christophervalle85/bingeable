import CryptoKit
import Foundation
import Security

/// Whose shows a device key stands for.
nonisolated enum SeasonAlertsOwner: Codable, Equatable, Sendable {
    case guest
    case account(uid: String)

    /// Their library's, which is also whose sign-in their list goes out under.
    var scopeID: String {
        switch self {
        case .guest: LibraryStore.guestScopeID
        case let .account(uid): uid
        }
    }
}

/// This device's keys for season alerts. The server knows a device only by its key, so a key that
/// is lost before it was removed can't be removed any more.
nonisolated struct SeasonAlertsKeys: Codable, Equatable, Sendable {
    /// Belongs to one owner and one stretch of having alerts on.
    struct Key: Codable, Equatable, Sendable {
        let value: String
        let owner: SeasonAlertsOwner

        init(owner: SeasonAlertsOwner) {
            var generator = SystemRandomNumberGenerator()
            let bytes = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
            value = bytes.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            self.owner = owner
        }

        /// What an alert sent for this key carries. It says nothing about the key itself.
        var tag: String {
            SHA256.hash(data: Data(value.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        }
    }

    /// A key whose record is gone, unless a list that was still on its way has brought it back.
    struct Removed: Codable, Equatable, Sendable {
        let key: Key
        let at: Date
    }

    /// Saved before it is first sent, so it can be removed whatever happens to the call.
    var current: Key?
    /// Keys whose records the server still has to delete.
    var toRemove: [Key] = []
    /// Keys sent with a list that the server never confirmed, so it may still save it.
    var unconfirmed: [Key] = []
    /// Those of them that were removed since, to be removed once more.
    var toRemoveAgain: [Removed] = []
    /// Who the alerts on this device are for.
    var person: SeasonAlertsOwner?
    /// The tags of that person's earlier keys. Their alerts can still be on the lock screen.
    var earlierTags: [String] = []
    /// Whose registration with Google still has to be deleted.
    var registrationToDelete: SeasonAlertsOwner?

    /// Stops using the current key.
    mutating func retireCurrent() {
        guard let key = current else { return }
        toRemove.append(key)
        earlierTags = (earlierTags + [key.tag]).suffix(5)
        current = nil
    }

    /// The server has deleted the record of one of `toRemove`.
    mutating func wasRemoved(_ key: Key, at date: Date) {
        toRemove.removeAll { $0 == key }
        guard unconfirmed.contains(key) else { return }
        unconfirmed.removeAll { $0 == key }
        toRemoveAgain.append(Removed(key: key, at: date))
    }
}

nonisolated protocol SeasonAlertsKeyStoring: Sendable {
    /// Nil when nothing was saved. Throws when that can't be known, as before the first unlock.
    func load() throws -> SeasonAlertsKeys?
    func save(_ keys: SeasonAlertsKeys) throws
}

/// Keeps the keys on this device only, so another device restored from its backup makes its own.
nonisolated struct SeasonAlertsKeychain: SeasonAlertsKeyStoring {
    var service = "com.kovalle.bingeable.season-alerts"

    struct Failure: Error { let status: OSStatus }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "keys"]
    }

    func load() throws -> SeasonAlertsKeys? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(
            query.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 } as CFDictionary, &result
        )
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure(status: status) }
        // Something unreadable would be so for good, and would keep alerts off.
        return try? JSONDecoder().decode(SeasonAlertsKeys.self, from: data)
    }

    func save(_ keys: SeasonAlertsKeys) throws {
        let values: [CFString: Any] = [
            kSecValueData: try JSONEncoder().encode(keys),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }
}
