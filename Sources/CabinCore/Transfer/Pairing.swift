import CryptoKit
import Foundation

/// The keychain access group both apps share for the iCloud-synced account secret. Each app
/// lists it in `keychain-access-groups` (team JLR4F273N8).
public let transferSharedAccessGroup = "JLR4F273N8.com.cabin.transfer"

// MARK: - Trusted devices

/// A device this one trusts for transfers.
public struct TrustedDevice: Codable, Sendable, Hashable, Identifiable {
    public enum Method: String, Codable, Sendable {
        /// Paired with a 6-digit code.
        case code
    }
    public var id: UUID
    public var name: String
    public var pairedAt: Date
    public var method: Method

    public init(id: UUID, name: String, pairedAt: Date = Date(), method: Method = .code) {
        self.id = id; self.name = name; self.pairedAt = pairedAt; self.method = method
    }

    public var device: TransferDevice { TransferDevice(id: id, name: name) }
}

/// This device's transfer id and the devices it has paired with by code, each with its own
/// 256-bit key, in the Keychain (this device only). Mac Settings lists `trustedDevices()`
/// with Remove; removing a device means restarting the listener without its key.
public final class PairingStore: Sendable {
    public static let service = "com.cabin.transfer.pairing"
    private static let localAccount = "local-device"
    private static let devicePrefix = "device."

    private let store: any SecretStore

    public init(store: any SecretStore = KeychainSecretStore(service: PairingStore.service)) {
        self.store = store
    }

    private struct Record: Codable {
        var device: TrustedDevice
        var key: Data
    }

    /// This device's random transfer id, created on first use. Never the hardware id.
    public func localDeviceID() -> UUID {
        if let d = store.data(for: Self.localAccount), let s = String(data: d, encoding: .utf8), let id = UUID(uuidString: s) {
            return id
        }
        let id = UUID()
        if (try? store.set(Data(id.uuidString.utf8), for: Self.localAccount, onlyIfAbsent: true)) == false {
            return localDeviceID()
        }
        return id
    }

    public func trust(_ device: TrustedDevice, key: SymmetricKey) throws {
        let record = Record(device: device, key: key.withUnsafeBytes { Data($0) })
        try store.set(JSONEncoder().encode(record), for: Self.devicePrefix + device.id.uuidString)
    }

    public func key(for deviceID: UUID) -> SymmetricKey? {
        record(deviceID).map { SymmetricKey(data: $0.key) }
    }

    public func device(_ id: UUID) -> TrustedDevice? { record(id)?.device }

    public func trustedDevices() -> [TrustedDevice] {
        store.accounts()
            .filter { $0.hasPrefix(Self.devicePrefix) }
            .compactMap { UUID(uuidString: String($0.dropFirst(Self.devicePrefix.count))) }
            .compactMap { record($0)?.device }
            .sorted { $0.pairedAt < $1.pairedAt }
    }

    public func remove(_ deviceID: UUID) { store.delete(Self.devicePrefix + deviceID.uuidString) }

    public func removeAll() { for d in trustedDevices() { remove(d.id) } }

    private func record(_ id: UUID) -> Record? {
        store.data(for: Self.devicePrefix + id.uuidString).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
    }
}

// MARK: - 6-digit code

/// Pairing with a code: the Mac shows six digits, the iPhone types them.
///
/// The code alone is weak (a million values), so it only protects a one-off pairing session
/// on the Mac's separate pairing listener (`TransferTLS.pairingServiceType`). Inside it, the
/// devices run an ephemeral X25519 exchange (`PairingHandshake`) and keep the resulting
/// 256-bit key. Someone who records the session and later brute-forces the code still can't
/// get that key; guessing live costs one handshake per try, and the Mac drops the code after
/// a few failures (M3).
public enum PairingCode {
    public static let length = 6

    public static func generate() -> String {
        var rng = SystemRandomNumberGenerator()
        return String(format: "%06d", Int.random(in: 0..<1_000_000, using: &rng))
    }

    /// Digits only ("123 456" → "123456"), or nil if it isn't six digits.
    public static func normalize(_ input: String) -> String? {
        let digits = input.filter { !$0.isWhitespace && $0 != "-" }
        return digits.count == length && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber) ? digits : nil
    }

    public static let identity = "pair.v1"

    /// The PSK for the pairing listener of `server` (its transfer id, from Bonjour TXT).
    public static func key(code: String, server: UUID) -> TransferKey {
        let secret = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(code.utf8)),
                                            salt: Data("cabin.pair.v1".utf8),
                                            info: Data("pair|\(server.uuidString)".utf8), outputByteCount: 32)
        return TransferKey(identity: identity, secret: secret)
    }
}

/// The key exchange inside a pairing session. Each side makes one, sends `publicKey` in a
/// `pairKey` message, and derives the same device key from the other's.
public struct PairingHandshake: Sendable {
    private let privateKey = Curve25519.KeyAgreement.PrivateKey()

    public init() {}

    public var publicKey: Data { privateKey.publicKey.rawRepresentation }

    /// - Parameters:
    ///   - code: the pairing session's PSK, mixed in so the result depends on the code too.
    ///   - server/client: the Mac's and the iPhone's transfer ids.
    public func deviceKey(peerPublicKey: Data, code: TransferKey, server: UUID, client: UUID) throws -> SymmetricKey {
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKey)
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: peer)
        return shared.hkdfDerivedSymmetricKey(using: SHA256.self,
                                              salt: code.secret.withUnsafeBytes { Data($0) },
                                              sharedInfo: Data("cabin.device.v1|\(server.uuidString)|\(client.uuidString)".utf8),
                                              outputByteCount: 32)
    }

    /// The PSK a paired client uses with the library listener.
    public static func key(client: UUID, deviceKey: SymmetricKey) -> TransferKey {
        TransferKey(identity: "dev.v1:\(client.uuidString)", secret: deviceKey)
    }
}

// MARK: - Same Apple Account

/// Auto-trust between devices on the same Apple Account: one 256-bit secret in iCloud Keychain,
/// in the access group both apps share. Whoever finds it missing creates it; a device that
/// can read it is trusted with no code.
///
/// Two devices can create it at once before iCloud syncs; iCloud keeps one, and until both
/// agree the handshake fails and the iPhone offers the code instead. Account trust can't be
/// revoked per device (signing out of iCloud Keychain does), so Settings only lists code
/// pairings.
public struct AccountTrust: Sendable {
    public static let service = "com.cabin.transfer.account"
    static let account = "shared-secret.v1"
    public static let identity = "acct.v1"

    private let store: any SecretStore

    public init(store: any SecretStore = KeychainSecretStore(service: AccountTrust.service,
                                                             accessGroup: transferSharedAccessGroup,
                                                             synchronizable: true)) {
        self.store = store
    }

    /// The shared secret, creating it when `create` is set and there is none yet.
    public func secret(create: Bool = false) -> SymmetricKey? {
        if let d = store.data(for: Self.account), d.count == 32 { return SymmetricKey(data: d) }
        guard create else { return nil }
        let fresh = SymmetricKey(size: .bits256)
        guard (try? store.set(fresh.withUnsafeBytes { Data($0) }, for: Self.account, onlyIfAbsent: true)) != nil else { return nil }
        return store.data(for: Self.account).map { SymmetricKey(data: $0) }
    }

    /// The PSK for `server`'s library listener, from the shared secret.
    public static func key(secret: SymmetricKey, server: UUID) -> TransferKey {
        let k = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: Data("cabin.account.v1".utf8),
                                       info: Data("server|\(server.uuidString)".utf8), outputByteCount: 32)
        return TransferKey(identity: identity, secret: k)
    }

    public func forget() { store.delete(Self.account) }
}

// MARK: - Which keys to use

/// Puts the trust sources together for the two ends.
public struct TransferTrust: Sendable {
    public var pairing: PairingStore
    public var account: AccountTrust

    public init(pairing: PairingStore = PairingStore(), account: AccountTrust = AccountTrust()) {
        self.pairing = pairing; self.account = account
    }

    /// Keys for the Mac's library listener: the account key (if iCloud Keychain has the secret)
    /// plus one per code-paired device.
    public func serverKeys() -> [TransferKey] {
        let me = pairing.localDeviceID()
        var keys: [TransferKey] = []
        if let s = account.secret(create: true) { keys.append(AccountTrust.key(secret: s, server: me)) }
        for d in pairing.trustedDevices() {
            if let k = pairing.key(for: d.id) { keys.append(PairingHandshake.key(client: d.id, deviceKey: k)) }
        }
        return keys
    }

    /// Keys the iPhone can try with `server`, best first: same account, then a code pairing.
    /// Empty means "ask for the code".
    public func clientKeys(server: UUID) -> [TransferKey] {
        var keys: [TransferKey] = []
        if let s = account.secret(create: true) { keys.append(AccountTrust.key(secret: s, server: server)) }
        if let k = pairing.key(for: server) {
            keys.append(PairingHandshake.key(client: pairing.localDeviceID(), deviceKey: k))
        }
        return keys
    }
}
