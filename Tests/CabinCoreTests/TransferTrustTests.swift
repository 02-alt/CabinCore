import CryptoKit
import Network
import XCTest
@testable import CabinCore

final class TransferTrustTests: XCTestCase {
    func testCodeFormatAndKeyDerivation() {
        for _ in 0..<50 { XCTAssertNotNil(PairingCode.normalize(PairingCode.generate())) }
        XCTAssertEqual(PairingCode.normalize(" 123 456 "), "123456")
        XCTAssertEqual(PairingCode.normalize("123-456"), "123456")
        XCTAssertNil(PairingCode.normalize("12345"))
        XCTAssertNil(PairingCode.normalize("12345a"))
        XCTAssertNil(PairingCode.normalize("١٢٣٤٥٦"), "non-ASCII digits")

        let mac = UUID()
        let a = PairingCode.key(code: "123456", server: mac).secret
        XCTAssertEqual(a, PairingCode.key(code: "123456", server: mac).secret)
        XCTAssertNotEqual(a, PairingCode.key(code: "123457", server: mac).secret)
        XCTAssertNotEqual(a, PairingCode.key(code: "123456", server: UUID()).secret, "bound to the Mac")
    }

    func testHandshakeAgreesAndDependsOnCode() throws {
        let mac = UUID(), phone = UUID()
        let code = PairingCode.key(code: "000111", server: mac)
        let m = PairingHandshake(), p = PairingHandshake()
        let km = try m.deviceKey(peerPublicKey: p.publicKey, code: code, server: mac, client: phone)
        let kp = try p.deviceKey(peerPublicKey: m.publicKey, code: code, server: mac, client: phone)
        XCTAssertEqual(km, kp)
        let other = try p.deviceKey(peerPublicKey: m.publicKey, code: PairingCode.key(code: "999999", server: mac),
                                    server: mac, client: phone)
        XCTAssertNotEqual(km, other)
    }

    func testPairingStoreCRUD() throws {
        let store = PairingStore(store: InMemorySecretStore())
        let me = store.localDeviceID()
        XCTAssertEqual(store.localDeviceID(), me)
        let phone = TrustedDevice(id: UUID(), name: "iPhone", pairedAt: Date(timeIntervalSince1970: 2))
        let pad = TrustedDevice(id: UUID(), name: "iPad", pairedAt: Date(timeIntervalSince1970: 1))
        let key = SymmetricKey(size: .bits256)
        try store.trust(phone, key: key)
        try store.trust(pad, key: SymmetricKey(size: .bits256))
        XCTAssertEqual(store.trustedDevices().map(\.name), ["iPad", "iPhone"])
        XCTAssertEqual(store.key(for: phone.id), key)
        store.remove(phone.id)
        XCTAssertNil(store.key(for: phone.id))
        XCTAssertEqual(store.trustedDevices(), [pad])
    }

    func testAccountSecretIsCreatedOnce() {
        let shared = InMemorySecretStore()
        let a = AccountTrust(store: shared), b = AccountTrust(store: shared)
        XCTAssertNil(a.secret())
        let s = a.secret(create: true)
        XCTAssertNotNil(s)
        XCTAssertEqual(b.secret(create: true), s, "second device reads, doesn't overwrite")
    }

    /// The real Keychain (login keychain on macOS, no entitlements needed): add, read, list, delete.
    func testKeychainStoreRoundTrip() throws {
        let store = KeychainSecretStore(service: "com.cabin.transfer.tests.\(UUID().uuidString)")
        defer { for a in store.accounts() { store.delete(a) } }
        try store.set(Data([1, 2]), for: "a")
        XCTAssertEqual(try store.set(Data([3]), for: "a", onlyIfAbsent: true), false)
        XCTAssertEqual(store.data(for: "a"), Data([1, 2]))
        try store.set(Data([4]), for: "a")
        XCTAssertEqual(store.data(for: "a"), Data([4]))
        XCTAssertEqual(store.accounts(), ["a"])
        store.delete("a")
        XCTAssertNil(store.data(for: "a"))
    }

    /// Code pairing on the pairing listener, then the paired iPhone opens the library listener.
    func testPairWithCodeThenConnect() async throws {
        let macTrust = TransferTrust(pairing: PairingStore(store: InMemorySecretStore()), account: AccountTrust(store: InMemorySecretStore()))
        let phoneTrust = TransferTrust(pairing: PairingStore(store: InMemorySecretStore()), account: AccountTrust(store: InMemorySecretStore()))
        // Different iCloud accounts: neither can read the other's account secret.
        let macID = macTrust.pairing.localDeviceID(), phoneID = phoneTrust.pairing.localDeviceID()
        XCTAssertEqual(phoneTrust.clientKeys(server: macID).count, 1, "only its own account key, which the Mac won't know")

        let code = PairingCode.generate()
        let pairKey = PairingCode.key(code: code, server: macID)
        let pairing = try TransferListener(keys: [pairKey], loopbackOnly: true)
        let macDevice = TransferDevice(id: macID, name: "Mac")
        let pairPort = try await pairing.start { conn in
            _ = Task {
                try await conn.start()
                guard case .control(.pairKey(let theirs)) = try await conn.receive() else { return }
                let hs = PairingHandshake()
                try await conn.send(.pairKey(PairKeyExchange(device: macDevice, publicKey: hs.publicKey)))
                let k = try hs.deviceKey(peerPublicKey: theirs.publicKey, code: pairKey, server: macID, client: theirs.device.id)
                try macTrust.pairing.trust(TrustedDevice(id: theirs.device.id, name: theirs.device.name), key: k)
            }
        }
        defer { pairing.cancel() }

        // A wrong code doesn't get past TLS.
        do {
            _ = try await TransferWireTests.connect(port: pairPort, key: PairingCode.key(code: code == "000000" ? "000001" : "000000", server: macID))
            XCTFail("wrong code must fail")
        } catch {}

        let c = try await TransferWireTests.connect(port: pairPort, key: PairingCode.key(code: code, server: macID))
        let hs = PairingHandshake()
        try await c.send(.pairKey(PairKeyExchange(device: TransferDevice(id: phoneID, name: "iPhone"), publicKey: hs.publicKey)))
        guard case .control(.pairKey(let mac)) = try await c.receive() else { return XCTFail("no pairKey") }
        let k = try hs.deviceKey(peerPublicKey: mac.publicKey, code: pairKey, server: macID, client: phoneID)
        try phoneTrust.pairing.trust(TrustedDevice(id: mac.device.id, name: mac.device.name), key: k)
        c.cancel()
        try await waitUntil { macTrust.pairing.key(for: phoneID) != nil }

        try await assertConnects(server: macTrust, client: phoneTrust, macID: macID)
    }

    /// Same Apple Account: the shared secret is all it takes.
    func testSameAccountConnectsWithoutPairing() async throws {
        let icloud = InMemorySecretStore()
        let macTrust = TransferTrust(pairing: PairingStore(store: InMemorySecretStore()), account: AccountTrust(store: icloud))
        let phoneTrust = TransferTrust(pairing: PairingStore(store: InMemorySecretStore()), account: AccountTrust(store: icloud))
        let macID = macTrust.pairing.localDeviceID()
        _ = macTrust.serverKeys()
        try await assertConnects(server: macTrust, client: phoneTrust, macID: macID)
    }

    // MARK: Helpers

    func assertConnects(server: TransferTrust, client: TransferTrust, macID: UUID) async throws {
        let listener = try TransferListener(keys: server.serverKeys(), loopbackOnly: true)
        let port = try await listener.start { conn in
            _ = Task {
                try await conn.start()
                if case .control(.hello) = try await conn.receive() {
                    try await conn.send(.hello(Hello(device: TransferDevice(id: macID, name: "Mac"))))
                }
            }
        }
        defer { listener.cancel() }
        var lastError: Error?
        for key in client.clientKeys(server: macID) {
            do {
                let c = try await TransferWireTests.connect(port: port, key: key)
                try await c.send(.hello(Hello(device: TransferDevice(id: client.pairing.localDeviceID(), name: "iPhone"))))
                guard case .control(.hello(let h)) = try await c.receive() else { return XCTFail("no hello") }
                XCTAssertEqual(h.device.id, macID)
                c.cancel()
                return
            } catch { lastError = error }
        }
        XCTFail("no client key worked: \(String(describing: lastError))")
    }

    func waitUntil(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition())
    }
}
