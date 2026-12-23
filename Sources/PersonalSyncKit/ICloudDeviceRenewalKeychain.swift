#if os(iOS) || os(macOS) || os(watchOS)
import CryptoKit
import Foundation
import Security

/// Separate product-specific, non-synchronizing items in the data protection
/// Keychain. ThisDeviceOnly items cannot migrate to a replacement device.
private struct ICloudRenewalKeychainItem: Sendable {
    let product: ICloudRenewalProduct
    let account: String
    var namespace = "icloud-renewal"

    private var identity: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.significanthobbies." + namespace + "." + product.rawValue,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true
        ]
    }

    func read() throws -> Data? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw ICloudRenewalError.secureStorageUnavailable }
        return data
    }

    /// Never replace an existing signing identity when two callers race.
    func insert(_ data: Data) throws -> Bool {
        var item = identity
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem { return false }
        guard status == errSecSuccess else { throw ICloudRenewalError.secureStorageUnavailable }
        return true
    }

    func save(_ data: Data) throws {
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(identity as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            if try insert(data) { return }
            let retry = SecItemUpdate(identity as CFDictionary, attributes as CFDictionary)
            guard retry == errSecSuccess else { throw ICloudRenewalError.secureStorageUnavailable }
        } else if status != errSecSuccess {
            throw ICloudRenewalError.secureStorageUnavailable
        }
    }

    func delete() throws {
        let status = SecItemDelete(identity as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ICloudRenewalError.secureStorageUnavailable }
    }
}

actor ICloudRenewalKeychainStateStore: ICloudRenewalStateStore {
    private let item: ICloudRenewalKeychainItem

    init(product: ICloudRenewalProduct, namespace: String = "icloud-renewal") {
        item = ICloudRenewalKeychainItem(product: product, account: "enrollment", namespace: namespace)
    }

    func load() throws -> ICloudRenewalEnrollment? {
        guard let data = try item.read() else { return nil }
        guard let value = try? JSONDecoder().decode(ICloudRenewalEnrollment.self, from: data), value.valid else {
            throw ICloudRenewalError.secureStorageUnavailable
        }
        return value
    }

    func save(_ enrollment: ICloudRenewalEnrollment) throws {
        guard enrollment.valid else { throw ICloudRenewalError.secureStorageUnavailable }
        try item.save(JSONEncoder().encode(enrollment))
    }

    func delete() throws { try item.delete() }
}

/// Only an in-flight claim and its bounded result are retained locally.
/// Separate namespace keeps execution consent independent of token renewal.
actor ICloudExecutionKeychainReceiptStore: ICloudExecutionReceiptStore {
    private let item: ICloudRenewalKeychainItem

    init(product: ICloudRenewalProduct) {
        item = ICloudRenewalKeychainItem(product: product, account: "receipt", namespace: "icloud-execution")
    }

    func load() throws -> ICloudExecutionReservation? {
        guard let data = try item.read() else { return nil }
        guard let reservation = try? JSONDecoder().decode(ICloudExecutionReservation.self, from: data), reservation.valid else {
            throw ICloudRenewalError.secureStorageUnavailable
        }
        return reservation
    }

    func save(_ reservation: ICloudExecutionReservation) throws {
        guard reservation.valid else { throw ICloudRenewalError.secureStorageUnavailable }
        try item.save(JSONEncoder().encode(reservation))
    }

    func delete() throws { try item.delete() }
}

/// A hosted grant is independent of both prior iCloud web renewal and the
/// native execution identity. No journal payload or Apple token lives here.
actor HostedJournalKeychainStore: HostedJournalIdentityStore {
    private let item: ICloudRenewalKeychainItem

    init(product: ICloudRenewalProduct) {
        item = ICloudRenewalKeychainItem(product: product, account: "enrollment", namespace: "icloud-hosted-journal")
    }

    func load() throws -> HostedJournalIdentity? {
        guard let data = try item.read() else { return nil }
        return try Self.decode(data)
    }

    static func decode(_ data: Data) throws -> HostedJournalIdentity {
        guard let identity = try? JSONDecoder().decode(HostedJournalIdentity.self, from: data), identity.valid else {
            throw ICloudRenewalError.secureStorageUnavailable
        }
        return identity
    }

    func save(_ identity: HostedJournalIdentity) throws {
        guard identity.valid else { throw ICloudRenewalError.secureStorageUnavailable }
        try item.save(JSONEncoder().encode(identity))
    }

    func delete() throws { try item.delete() }
}

/// Prefer a hardware-backed P-256 signing key. On hardware without a Secure
/// Enclave, store a P-256 private key in the same non-migrating Keychain.
actor ICloudRenewalKeychainIdentity: ICloudRenewalSigningIdentity {
    private enum Backing: String, Codable { case secureEnclave, keychain }
    private struct StoredKey: Codable {
        let backing: Backing
        let representation: Data
    }

    private enum Key {
        case secureEnclave(SecureEnclave.P256.Signing.PrivateKey)
        case keychain(P256.Signing.PrivateKey)

        var publicKey: Data {
            switch self {
            case let .secureEnclave(key): key.publicKey.x963Representation
            case let .keychain(key): key.publicKey.x963Representation
            }
        }

        func sign(_ message: Data) throws -> Data {
            switch self {
            case let .secureEnclave(key): try key.signature(for: message).rawRepresentation
            case let .keychain(key): try key.signature(for: message).rawRepresentation
            }
        }

        var stored: StoredKey {
            switch self {
            case let .secureEnclave(key): .init(backing: .secureEnclave, representation: key.dataRepresentation)
            case let .keychain(key): .init(backing: .keychain, representation: key.rawRepresentation)
            }
        }
    }

    private let item: ICloudRenewalKeychainItem

    init(product: ICloudRenewalProduct, namespace: String = "icloud-renewal") {
        item = ICloudRenewalKeychainItem(product: product, account: "signing-identity", namespace: namespace)
    }

    func preparePublicKey() throws -> Data {
        if let key = try existingKey() { return key.publicKey }
        let key: Key
        do {
            if SecureEnclave.isAvailable {
                guard let access = SecAccessControlCreateWithFlags(
                    nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .privateKeyUsage, nil
                ) else { throw ICloudRenewalError.secureIdentityUnavailable }
                key = .secureEnclave(try SecureEnclave.P256.Signing.PrivateKey(
                    compactRepresentable: false, accessControl: access
                ))
            } else {
                key = .keychain(P256.Signing.PrivateKey())
            }
        } catch { throw ICloudRenewalError.secureIdentityUnavailable }
        if try item.insert(JSONEncoder().encode(key.stored)) { return key.publicKey }
        // The non-overwriting insertion lost an identity creation race.
        guard let existing = try existingKey() else { throw ICloudRenewalError.secureIdentityUnavailable }
        return existing.publicKey
    }

    func existingPublicKey() throws -> Data {
        guard let key = try existingKey() else { throw ICloudRenewalError.secureIdentityUnavailable }
        return key.publicKey
    }

    func sign(_ message: Data) throws -> Data {
        guard let key = try existingKey() else { throw ICloudRenewalError.secureIdentityUnavailable }
        do { return try key.sign(message) }
        catch { throw ICloudRenewalError.secureIdentityUnavailable }
    }

    func delete() throws { try item.delete() }

    private func existingKey() throws -> Key? {
        guard let data = try item.read() else { return nil }
        do {
            let stored = try JSONDecoder().decode(StoredKey.self, from: data)
            switch stored.backing {
            case .secureEnclave:
                return .secureEnclave(try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: stored.representation))
            case .keychain:
                return .keychain(try P256.Signing.PrivateKey(rawRepresentation: stored.representation))
            }
        } catch { throw ICloudRenewalError.secureIdentityUnavailable }
    }
}
#endif
