import Foundation
import Security

/// Small key → bytes store for transfer secrets. The real one is the Keychain; tests use
/// `InMemorySecretStore`.
public protocol SecretStore: Sendable {
    func data(for account: String) -> Data?
    /// Add, or replace if present. With `onlyIfAbsent`, keep an existing value and return
    /// false (used so two devices racing to create the account secret settle on one).
    @discardableResult
    func set(_ data: Data, for account: String, onlyIfAbsent: Bool) throws -> Bool
    func delete(_ account: String)
    func accounts() -> [String]
}

public extension SecretStore {
    func set(_ data: Data, for account: String) throws { try set(data, for: account, onlyIfAbsent: false) }
}

public struct KeychainError: Error, Equatable {
    public var status: OSStatus
    public init(status: OSStatus) { self.status = status }
}

/// Generic-password items under one service.
///
/// - `accessGroup`: a keychain-access-groups entry both apps carry
///   (`JLR4F273N8.com.cabin.transfer`) — needs the entitlement and, on macOS, the
///   data-protection keychain.
/// - `synchronizable`: iCloud Keychain. Only for the account secret; device keys stay put.
/// - `dataProtection`: macOS only. Needs a provisioned build (application-identifier), so the
///   unsigned `package.sh debug` build uses the login keychain instead, like `Keychain` does.
public struct KeychainSecretStore: SecretStore {
    public var service: String
    public var accessGroup: String?
    public var synchronizable: Bool
    public var dataProtection: Bool

    public init(service: String, accessGroup: String? = nil, synchronizable: Bool = false, dataProtection: Bool = false) {
        self.service = service
        self.accessGroup = accessGroup
        self.synchronizable = synchronizable
        self.dataProtection = dataProtection || synchronizable || accessGroup != nil
    }

    private func base(_ account: String? = nil) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        if let account { q[kSecAttrAccount as String] = account }
        if let accessGroup { q[kSecAttrAccessGroup as String] = accessGroup }
        q[kSecAttrSynchronizable as String] = synchronizable ? kCFBooleanTrue : kCFBooleanFalse
        #if os(macOS)
        if dataProtection { q[kSecUseDataProtectionKeychain as String] = true }
        #endif
        return q
    }

    public func data(for account: String) -> Data? {
        var q = base(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    @discardableResult
    public func set(_ data: Data, for account: String, onlyIfAbsent: Bool) throws -> Bool {
        var add = base(account)
        add[kSecValueData as String] = data
        // Background transfers run with the phone locked (after first unlock). Synced items
        // can't be ThisDeviceOnly.
        add[kSecAttrAccessible as String] = synchronizable ? kSecAttrAccessibleAfterFirstUnlock
                                                           : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            if onlyIfAbsent { return false }
            status = SecItemUpdate(base(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return true
    }

    public func delete(_ account: String) { SecItemDelete(base(account) as CFDictionary) }

    /// Account names only: the macOS login keychain can't return data for several items at once.
    public func accounts() -> [String] {
        var q = base()
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let items = out as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
    }
}

/// For tests and previews.
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    public init() {}
    public func data(for account: String) -> Data? { lock.withLock { items[account] } }
    @discardableResult
    public func set(_ data: Data, for account: String, onlyIfAbsent: Bool) throws -> Bool {
        lock.withLock {
            if onlyIfAbsent, items[account] != nil { return false }
            items[account] = data
            return true
        }
    }
    public func delete(_ account: String) { lock.withLock { _ = items.removeValue(forKey: account) } }
    public func accounts() -> [String] { lock.withLock { Array(items.keys) } }
}
