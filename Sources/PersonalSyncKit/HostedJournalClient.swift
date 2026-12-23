#if os(iOS) || os(macOS) || os(watchOS)
import CryptoKit
import Foundation

/// The authority is selected by the product service. Native clients must
/// persist their migration/authority state separately from these credentials.
public struct HostedJournalAuthority: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case staging, active, frozen, cancelled }

    public let epoch: String
    public let consentRevision: Int64
    public let state: State
    public let sequence: Int64
    public let mcpAllowed: Bool
    public let nativeAllowed: Bool
    public let nativeRevision: Int64

    public var isValid: Bool {
        UUID(uuidString: epoch)?.uuidString.lowercased() == epoch &&
            [consentRevision, sequence, nativeRevision].allSatisfy { (0...9_007_199_254_740_991).contains($0) }
    }
}

/// Semantic transport actions. Product-specific record and receipt schemas
/// belong to the consuming application, not this identity transport.
public enum HostedJournalOperation: String, Sendable {
    case status, stage, activate, commit, changes, abort, revoke, erase, semantic
    case authorizeMcp = "authorize-mcp"

    fileprivate var requiresConfirmation: Bool { [.activate, .abort, .revoke, .erase, .authorizeMcp, .semantic].contains(self) }
}

public enum HostedJournalError: LocalizedError, Equatable, Sendable {
    case confirmationRequired
    case invalidTicket
    case invalidPayload
    case invalidResponse
    case alreadyEnrolled
    case enrollmentRequired
    case enrollmentPending
    case nativeAccessDisabled
    case accountMismatch
    case serviceUnavailable
    case networkUnavailable
    case cancelled
    case identity(ICloudRenewalError)
    case server(code: String, status: Int)

    public var errorDescription: String? {
        switch self {
        case .confirmationRequired: "Confirm this journal change on your device."
        case .invalidTicket: "Paste a valid hosted journal setup code from ChatGPT."
        case .invalidPayload: "The journal request is invalid or too large."
        case .invalidResponse: "The hosted journal returned an invalid response."
        case .alreadyEnrolled: "This device already has a hosted journal identity."
        case .enrollmentRequired: "Connect this device to your hosted journal first."
        case .enrollmentPending: "Recover the previous hosted journal setup before starting another."
        case .nativeAccessDisabled: "Hosted journal access is disabled on this device."
        case .accountMismatch: "Use the Apple Account connected to this journal."
        case .serviceUnavailable: "The hosted journal service is unavailable."
        case .networkUnavailable: "The hosted journal could not be reached. Your saved changes can retry."
        case .cancelled: "The journal request was interrupted."
        case let .identity(error): error.localizedDescription
        case let .server(code, _):
            switch code {
            case "conflict": "This journal changed elsewhere. Refresh to resolve the conflict."
            case "invalid_enrollment": "This setup code expired or was consumed. Recover the previous setup before retrying."
            case "invalid_device": "This device is no longer authorized for the hosted journal."
            case "account_mismatch": "Use the Apple Account connected to this journal."
            case "busy": "Another journal change is in progress. Try again shortly."
            case "reconnect_required": "Reconnect the original journal before completing setup."
            case "authority_changed", "consent_changed": "Journal authority or consent changed. Refresh the connection before continuing."
            case "protected_record": "This protected journal record requires an action in the native app."
            case "reference_missing": "A required journal or planner record could not be found."
            default: "The hosted journal could not complete this request."
            }
        }
    }

    static func sanitized(_ error: Error) -> Self {
        if let value = error as? Self { return value }
        if let value = error as? ICloudRenewalError { return .identity(value) }
        if error is CancellationError { return .cancelled }
        return .serviceUnavailable
    }
}

public enum HostedJournalIdentityStatus: String, Sendable {
    case notEnrolled, pendingEnrollment, enrolled, disabled
}

struct HostedJournalIdentity: Codable, Equatable, Sendable {
    let deviceID: String
    let ownerFingerprint: String
    var pendingExpiresAt: Date?
    var disabled = false
    var pendingTicketDigest: String? = nil
    var activeReplicaOnly: Bool? = nil
    /// Set only on a verified server response retiring this signer.
    var retired: Bool? = nil

    var valid: Bool {
        ICloudRenewalWire.isHexID(deviceID) && ICloudRenewalWire.isHexID(ownerFingerprint) &&
            pendingTicketDigest.map(ICloudRenewalWire.isHexID) != false &&
            (retired != true || disabled)
    }
    var status: HostedJournalIdentityStatus {
        if disabled { return .disabled }
        return pendingExpiresAt == nil ? .enrolled : .pendingEnrollment
    }
}

protocol HostedJournalIdentityStore: Sendable {
    func load() async throws -> HostedJournalIdentity?
    func save(_ identity: HostedJournalIdentity) async throws
    func delete() async throws
}

enum HostedJournalEndpoint: String, Sendable {
    case enrollStart = "/icloud/hosted/enroll/start"
    case enrollFinish = "/icloud/hosted/enroll/finish"
    case challenge = "/icloud/hosted/challenge"
    case status = "/icloud/hosted/status"
    case stage = "/icloud/hosted/stage"
    case activate = "/icloud/hosted/activate"
    case commit = "/icloud/hosted/commit"
    case changes = "/icloud/hosted/changes"
    case abort = "/icloud/hosted/abort"
    case revoke = "/icloud/hosted/revoke"
    case erase = "/icloud/hosted/erase"
    case authorizeMcp = "/icloud/hosted/authorize-mcp"
    case semantic = "/icloud/hosted/semantic"

    init(operation: HostedJournalOperation) throws {
        guard let endpoint = Self(rawValue: "/icloud/hosted/" + operation.rawValue) else { throw HostedJournalError.invalidPayload }
        self = endpoint
    }
}

protocol HostedJournalTransport: Sendable {
    func post(_ endpoint: HostedJournalEndpoint, body: Data) async throws -> Data
}

enum HostedJournalWire {
    static let maxPayload = 600_000
    static let maxEnvelope = 3 * 1024 * 1024

    static func signedMessage(product: ICloudRenewalProduct, purpose: String, deviceID: String,
                              challenge: String, payload: String) -> Data {
        ICloudRenewalWire.signedMessage(product: product, purpose: purpose, deviceID: deviceID,
                                        challenge: challenge, webToken: payload, domain: "fleet-icloud-hosted-v1")
    }

    static func payloadString(_ data: Data) throws -> String {
        guard data.count <= maxPayload, let string = String(data: data, encoding: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
            throw HostedJournalError.invalidPayload
        }
        return string
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: text) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: text) else { throw HostedJournalError.invalidResponse }
            return date
        }
        return decoder
    }
}

/// Hosted native sync uses an identity separate from both direct renewal and
/// device execution. The SDK transports only signed, owner-bound requests.
/// The app must durably reserve mutation IDs and commit returned versions and
/// cursors with its local journal before advancing the outbox.
public actor HostedJournalClient {
    private let product: ICloudRenewalProduct
    private let transport: any HostedJournalTransport
    private let tokenProvider: any ICloudRenewalTokenProvider
    private let signingIdentity: any ICloudRenewalSigningIdentity
    private let store: any HostedJournalIdentityStore
    private let gate: ICloudRenewalOperationGate
    private let processLock: ICloudExecutionProcessLock?
    private let now: @Sendable () -> Date

    public init(product: ICloudRenewalProduct) {
        self.product = product
        transport = HostedJournalHTTPTransport(product: product)
        tokenProvider = ICloudRenewalCloudKitTokenProvider(product: product)
        signingIdentity = ICloudRenewalKeychainIdentity(product: product, namespace: "icloud-hosted-journal")
        store = HostedJournalKeychainStore(product: product)
        // The existing execution lock also prevents this device from
        // overlapping native fallback and hosted migration operations.
        gate = .execution
        processLock = ICloudExecutionProcessLock()
        now = { Date() }
    }

    init(product: ICloudRenewalProduct, transport: any HostedJournalTransport,
         tokenProvider: any ICloudRenewalTokenProvider, signingIdentity: any ICloudRenewalSigningIdentity,
         store: any HostedJournalIdentityStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.product = product
        self.transport = transport
        self.tokenProvider = tokenProvider
        self.signingIdentity = signingIdentity
        self.store = store
        self.now = now
        gate = ICloudRenewalOperationGate()
        processLock = nil
    }

    /// This describes local credentials, never the authoritative server mode.
    public func localIdentityStatus() async throws -> HostedJournalIdentityStatus {
        do { return try await storedIdentity()?.status ?? .notEnrolled }
        catch { throw HostedJournalError.sanitized(error) }
    }

    /// Distinguish a server-confirmed retired grant from a signer disabled
    /// locally before a revoke acknowledgement. Checking this state never
    /// proves a different Apple owner's grant or makes a network request.
    public func localIdentityRetired() async throws -> Bool {
        try await exclusive {
            guard let device = try await storedIdentity() else { return false }
            try await requireOwner(device)
            return device.retired == true
        }
    }

    /// The local signer identifier is suitable for binding a product replica
    /// to that exact enrollment. Verify the current Apple Account first.
    public func localDeviceID() async throws -> String? {
        try await exclusive {
            guard let device = try await storedIdentity() else { return nil }
            try await requireOwner(device)
            return device.deviceID
        }
    }

    /// The native journal must durably lock old writers before remote finish.
    /// Either lock it before calling this method or supply an idempotent
    /// `beforeFinish` callback to do so after ticket and Apple preflight. The
    /// callback receives the persisted device identifier and must not call
    /// back into this client. A failed callback leaves the pending identity
    /// available for recovery, without submitting the remote finish.
    public func enroll(
        ticket: String, confirmed: Bool, activeReplicaOnly: Bool = false,
        beforeFinish: (@Sendable (String) async throws -> Void)? = nil
    ) async throws -> HostedJournalAuthority {
        guard confirmed else { throw HostedJournalError.confirmationRequired }
        let ticket = ticket.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ICloudRenewalWire.isHexID(ticket) else { throw HostedJournalError.invalidTicket }
        return try await exclusive {
            let previous = try await storedIdentity()
            let ticketDigest = SHA256.hash(data: Data(ticket.utf8)).map { String(format: "%02x", $0) }.joined()
            if let previous {
                guard previous.status == .pendingEnrollment else { throw HostedJournalError.alreadyEnrolled }
                guard previous.pendingTicketDigest == ticketDigest, (previous.activeReplicaOnly == true) == activeReplicaOnly else { throw HostedJournalError.enrollmentPending }
            }
            let owner = try await tokenProvider.currentOwnerFingerprint()
            guard ICloudRenewalWire.isHexID(owner) else { throw HostedJournalError.accountMismatch }
            if let previous, previous.ownerFingerprint != owner { throw HostedJournalError.accountMismatch }
            let publicKey = try await (previous == nil ? signingIdentity.preparePublicKey() : signingIdentity.existingPublicKey())
            guard publicKey.count == 65, publicKey.first == 4,
                  (try? P256.Signing.PublicKey(x963Representation: publicKey)) != nil else {
                throw HostedJournalError.identity(.secureIdentityUnavailable)
            }
            let start: Started = try decode(try await post(.enrollStart, Start(ticket: ticket, publicKey: publicKey.base64URL, activeReplicaOnly: activeReplicaOnly ? true : nil)))
            guard ICloudRenewalWire.isHexID(start.deviceId), ICloudRenewalWire.isHexID(start.challenge),
                  ICloudRenewalWire.validAPIIdentifier(start.apiToken) else { throw HostedJournalError.invalidResponse }
            // A callback can fence the current Apple account's source before
            // finish verifies its token. Require the ticket's pinned account
            // fingerprint up front for this mode.
            if activeReplicaOnly || beforeFinish != nil || start.appleOwnerFingerprint != nil {
                guard start.appleOwnerFingerprint == owner else { throw HostedJournalError.accountMismatch }
            }
            let window = try window(expiry: start.expiresAt, serverNow: start.serverNow, maximum: 600)
            if let previous, previous.deviceID != start.deviceId { throw HostedJournalError.enrollmentPending }
            var device = HostedJournalIdentity(deviceID: start.deviceId, ownerFingerprint: owner,
                                               pendingExpiresAt: window.localExpiry, pendingTicketDigest: ticketDigest,
                                               activeReplicaOnly: activeReplicaOnly ? true : nil)
            let token = try await tokenProvider.fetchWebToken(apiToken: start.apiToken, expectedOwnerFingerprint: owner)
            guard !token.isEmpty, token.utf16.count <= 8192 else { throw HostedJournalError.identity(.appleAuthorizationRequired) }
            try await requireOwner(device)
            try window.check()
            let signature = try await sign(purpose: "enroll", device: device, challenge: start.challenge, payload: token)
            try window.check()
            // Persist only once all preflight checks pass. A subsequent
            // lost finish response must be recoverable with this exact key.
            try await store.save(device)
            do { try window.check() }
            catch {
                if previous == nil { try await store.delete() }
                throw error
            }
            if let beforeFinish {
                try await requireOwner(device)
                try await beforeFinish(device.deviceID)
                // The callback may have created durable migration state. Keep
                // its signer even if the account changes or challenge expires.
                try await requireOwner(device)
                try window.check()
            }
            let reply: Finished = try decode(try await post(.enrollFinish, Finish(ticket: ticket, deviceId: device.deviceID,
                                                                               challenge: start.challenge, webToken: token, signature: signature)))
            guard reply.deviceId == device.deviceID, reply.authority.isValid else { throw HostedJournalError.invalidResponse }
            try await requireOwner(device)
            guard !activeReplicaOnly || reply.authority.state == .active else {
                // A remote grant might exist despite an unexpected reply.
                // Keep the pending signer for explicit status/revoke recovery.
                throw HostedJournalError.nativeAccessDisabled
            }
            device.pendingExpiresAt = nil
            device.pendingTicketDigest = nil
            device.disabled = !reply.authority.nativeAllowed || reply.authority.state == .cancelled
            if device.disabled { device.retired = true }
            try await store.save(device)
            return reply.authority
        }
    }

    /// An absent local credential cannot prove that a server authority does
    /// not exist. The app must not use this to switch to old iCloud storage.
    public func authority() async throws -> HostedJournalAuthority {
        try decodeAuthority(await request(.status, payload: Data("{}".utf8)))
    }

    /// Use exactly the durable payload stored by the app for a mutation retry.
    /// This does not regenerate a request ID or resubmit an operation itself.
    public func request(_ operation: HostedJournalOperation, payload data: Data, confirmed: Bool = false) async throws -> Data {
        if operation.requiresConfirmation && !confirmed { throw HostedJournalError.confirmationRequired }
        let payload = try HostedJournalWire.payloadString(data)
        return try await exclusive { try await requestLocked(operation, payload: payload) }
    }

    private func requestLocked(_ operation: HostedJournalOperation, payload: String) async throws -> Data {
        guard var device = try await storedIdentity() else { throw HostedJournalError.enrollmentRequired }
        if device.pendingExpiresAt != nil && operation != .status && operation != .revoke {
            throw HostedJournalError.enrollmentPending
        }
        if device.disabled && operation != .status && operation != .revoke {
            throw HostedJournalError.nativeAccessDisabled
        }
        // Disable locally before attempting remote revocation, even if
        // the network or original Apple Account is unavailable.
        if operation == .revoke {
            device.disabled = true
            try await store.save(device)
        } else { try await requireOwner(device) }
        let challenge: Challenge
        do {
            challenge = try decode(try await post(.challenge, ChallengeRequest(deviceId: device.deviceID, purpose: operation.rawValue)))
        } catch let error as HostedJournalError {
            // Status challenge rejection is definitive: the service returns
            // busy while pending proof could still complete.
            if operation == .status, case .server(code: "invalid_device", _) = error {
                device.pendingExpiresAt = nil
                device.pendingTicketDigest = nil
                device.disabled = true
                device.retired = true
                try await store.save(device)
            }
            throw error
        }
        guard ICloudRenewalWire.validChallenge(challenge.challenge) else { throw HostedJournalError.invalidResponse }
        let window = try window(expiry: challenge.expiresAt, serverNow: challenge.serverNow, maximum: 300)
        if operation != .revoke { try await requireOwner(device) }
        let signature = try await sign(purpose: operation.rawValue, device: device, challenge: challenge.challenge, payload: payload)
        try window.check()
        let result = try await post(HostedJournalEndpoint(operation: operation), Signed(deviceId: device.deviceID,
                                                    challenge: challenge.challenge, payload: payload, signature: signature))
        if operation != .revoke { try await requireOwner(device) }
        if [.status, .activate, .abort, .revoke, .erase, .authorizeMcp].contains(operation) {
            let authority = try decodeAuthority(result)
            if operation == .abort, authority.state != .cancelled { throw HostedJournalError.invalidResponse }
            if operation == .revoke, authority.nativeAllowed { throw HostedJournalError.invalidResponse }
            if operation == .erase, authority.state != .frozen || authority.nativeAllowed || authority.mcpAllowed {
                throw HostedJournalError.invalidResponse
            }
            if operation == .authorizeMcp, authority.state != .active || !authority.nativeAllowed || !authority.mcpAllowed {
                throw HostedJournalError.invalidResponse
            }
            let retired = !authority.nativeAllowed || authority.state == .cancelled
            if device.activeReplicaOnly == true, authority.state != .active, !retired {
                // A lost or unexpected enrollment finish cannot promote an
                // active-only signer through a non-active status response.
                guard device.pendingExpiresAt != nil, operation == .status else { throw HostedJournalError.nativeAccessDisabled }
                return result
            }
            device.pendingExpiresAt = nil
            device.pendingTicketDigest = nil
            device.disabled = device.disabled || retired
            if retired { device.retired = true }
            try await store.save(device)
        }
        return result
    }

    /// After the server positively confirms cancellation or native grant
    /// revocation, the app may clear only the retired native identity.
    /// Durable retirement is retained until both local deletions succeed.
    public func forgetRetiredEnrollment(confirmed: Bool) async throws {
        guard confirmed else { throw HostedJournalError.confirmationRequired }
        try await exclusive {
            guard let original = try await storedIdentity() else { throw HostedJournalError.enrollmentRequired }
            try await requireOwner(original)
            if original.retired != true {
                do {
                    let current = try decodeAuthority(await requestLocked(.status, payload: "{}"))
                    guard current.state == .cancelled || !current.nativeAllowed else { throw HostedJournalError.enrollmentPending }
                } catch let error as HostedJournalError {
                    guard case .server(code: "invalid_device", _) = error else { throw error }
                }
            }
            guard let device = try await storedIdentity(), device.retired == true else {
                throw HostedJournalError.enrollmentPending
            }
            try await requireOwner(device)
            try await signingIdentity.delete()
            try await store.delete()
        }
    }

    /// For an explicit device-recovery flow when the prior signer cannot
    /// reach its status endpoint (for example, after another device replaced
    /// it). This only removes the local signing credential. The app must keep
    /// its migration lock/hosted authority marker, journal, and outbox, then
    /// request a fresh owner-authorized recovery ticket. No source fallback
    /// or server consent change is authorized by this method.
    public func resetLocalKeyForRecovery(confirmed: Bool) async throws {
        guard confirmed else { throw HostedJournalError.confirmationRequired }
        try await exclusive {
            guard var device = try await storedIdentity() else { return }
            try await requireOwner(device)
            if !device.disabled, let expiry = device.pendingExpiresAt, expiry.addingTimeInterval(180) > now() {
                throw HostedJournalError.enrollmentPending
            }
            device.disabled = true
            try await store.save(device)
            try await signingIdentity.delete()
            try await store.delete()
        }
    }

    private func storedIdentity() async throws -> HostedJournalIdentity? {
        let value = try await store.load()
        guard value?.valid != false else { throw HostedJournalError.identity(.secureStorageUnavailable) }
        return value
    }

    private func requireOwner(_ device: HostedJournalIdentity) async throws {
        guard try await tokenProvider.currentOwnerFingerprint() == device.ownerFingerprint else { throw HostedJournalError.accountMismatch }
        try Task.checkCancellation()
    }

    private func sign(purpose: String, device: HostedJournalIdentity, challenge: String, payload: String) async throws -> String {
        let signature = try await signingIdentity.sign(HostedJournalWire.signedMessage(product: product, purpose: purpose,
                                                                            deviceID: device.deviceID, challenge: challenge, payload: payload))
        guard signature.count == 64 else { throw HostedJournalError.identity(.secureIdentityUnavailable) }
        try Task.checkCancellation()
        return signature.base64URL
    }

    private func post(_ endpoint: HostedJournalEndpoint, _ value: some Encodable) async throws -> Data {
        try Task.checkCancellation()
        let body = try JSONEncoder().encode(value)
        guard body.count <= HostedJournalWire.maxEnvelope else { throw HostedJournalError.invalidPayload }
        let result = try await transport.post(endpoint, body: body)
        guard result.count <= HostedJournalWire.maxEnvelope,
              (try? JSONSerialization.jsonObject(with: result)) is [String: Any] else { throw HostedJournalError.invalidResponse }
        return result
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do { return try HostedJournalWire.decoder().decode(T.self, from: data) }
        catch { throw HostedJournalError.invalidResponse }
    }

    private func decodeAuthority(_ data: Data) throws -> HostedJournalAuthority {
        let authority: HostedJournalAuthority = try decode(data)
        guard authority.isValid else { throw HostedJournalError.invalidResponse }
        return authority
    }

    private func window(expiry: Date, serverNow: Date, maximum: TimeInterval) throws -> Window {
        let lifetime = expiry.timeIntervalSince(serverNow)
        guard lifetime > 0, lifetime <= maximum + 1 else { throw HostedJournalError.identity(.challengeExpired) }
        return .init(deadline: ContinuousClock.now.advanced(by: .seconds(lifetime)), localExpiry: now().addingTimeInterval(lifetime))
    }

    private func exclusive<T: Sendable>(_ work: () async throws -> T) async throws -> T {
        do { try await gate.acquire(product) }
        catch { throw HostedJournalError.sanitized(error) }
        do {
            try Task.checkCancellation()
            let value: T
            if let processLock {
                let descriptor = try processLock.acquire(product: product)
                defer { ICloudExecutionProcessLock.release(descriptor) }
                value = try await work()
            } else { value = try await work() }
            await gate.release(product)
            return value
        } catch {
            await gate.release(product)
            throw HostedJournalError.sanitized(error)
        }
    }

    private struct Start: Encodable { let ticket: String; let publicKey: String; let activeReplicaOnly: Bool? }
    private struct Started: Decodable {
        let deviceId: String; let challenge: String; let expiresAt: Date; let serverNow: Date; let apiToken: String
        let appleOwnerFingerprint: String?
    }
    private struct Finish: Encodable {
        let ticket: String; let deviceId: String; let challenge: String; let webToken: String; let signature: String
    }
    private struct Finished: Decodable { let deviceId: String; let authority: HostedJournalAuthority }
    private struct ChallengeRequest: Encodable { let deviceId: String; let purpose: String }
    private struct Challenge: Decodable { let challenge: String; let expiresAt: Date; let serverNow: Date }
    private struct Signed: Encodable { let deviceId: String; let challenge: String; let payload: String; let signature: String }
    private struct Window {
        let deadline: ContinuousClock.Instant
        let localExpiry: Date
        func check() throws {
            guard ContinuousClock.now < deadline else { throw HostedJournalError.identity(.challengeExpired) }
            try Task.checkCancellation()
        }
    }
}
#endif
