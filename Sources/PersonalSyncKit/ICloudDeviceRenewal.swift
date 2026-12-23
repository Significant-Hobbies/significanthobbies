#if os(iOS) || os(macOS) || os(watchOS)
import CryptoKit
import Foundation
import Observation

/// Each supported product owns its own Apple container and companion origin.
/// Adding another product requires an explicit binding here.
public enum ICloudRenewalProduct: String, CaseIterable, Sendable {
    case anchor, calorie

    var companionOrigin: URL {
        switch self {
        case .anchor: URL(string: "https://anchor-icloud-mcp.sarthakagrawal927.workers.dev")!
        case .calorie: URL(string: "https://calorie-icloud-mcp.sarthakagrawal927.workers.dev")!
        }
    }

    var containerIdentifier: String {
        switch self {
        case .anchor: "iCloud.com.significanthobbies.anchor"
        case .calorie: "iCloud.com.significanthobbies.calorie"
        }
    }
}

public enum ICloudRenewalState: String, Codable, Equatable, Sendable {
    case notEnrolled, pendingEnrollment, enrolled, revocationPending
}

/// Local device status. No Apple token, API identifier, signing key, or
/// enrollment ticket is exposed to the hosting app.
public struct ICloudRenewalStatus: Equatable, Sendable {
    public let state: ICloudRenewalState
    public let deviceID: String?
    public let lastRenewedAt: Date?

    public static let notEnrolled = Self(state: .notEnrolled, deviceID: nil, lastRenewedAt: nil)

    public var isEnrolled: Bool { state == .enrolled }
}

public enum ICloudRenewalError: LocalizedError, Equatable, Sendable {
    case confirmationRequired
    case invalidTicket
    case invalidDeviceName
    case operationInProgress
    case enrollmentRequired
    case alreadyEnrolled
    case pendingEnrollment
    case revocationPending
    case secureStorageUnavailable
    case secureIdentityUnavailable
    case appleAccountUnavailable
    case appleAuthorizationRequired
    case browserPairingRequired
    case accountMismatch
    case invalidResponse
    case enrollmentExpired
    case deviceNotAuthorized
    case deviceLimit
    case challengeExpired
    case executionJobExpired
    case executionResultRejected
    case busy
    case serviceUnavailable
    case networkUnavailable
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .confirmationRequired: "Confirm this change on your device."
        case .invalidTicket: "Paste a valid enrollment ticket from the connected assistant."
        case .invalidDeviceName: "Enter a device name of 1 to 80 characters."
        case .operationInProgress: "Another iCloud connection change is in progress."
        case .enrollmentRequired: "Enroll this device to renew your iCloud connection."
        case .alreadyEnrolled: "This device is already enrolled."
        case .pendingEnrollment: "Recover or revoke the pending enrollment before starting a new one."
        case .revocationPending: "Finish revoking this device before enrolling again."
        case .secureStorageUnavailable: "The device's secure connection storage is unavailable."
        case .secureIdentityUnavailable: "This device's signing identity is unavailable. Revoke this device from the connected assistant, then retry local revocation."
        case .appleAccountUnavailable: "Sign in to iCloud on this device and try again."
        case .appleAuthorizationRequired: "Apple could not renew the iCloud authorization. Try again while signed in."
        case .browserPairingRequired: "Apple requires browser authorization for this private iCloud connection. Ask your connected assistant to connect iCloud in your browser."
        case .accountMismatch: "Use the Apple Account associated with this connected journal."
        case .invalidResponse: "The iCloud connection service returned an invalid response."
        case .enrollmentExpired: "The enrollment attempt expired or was consumed. Request a new ticket or recover a pending enrollment."
        case .deviceNotAuthorized: "This device is no longer authorized. Enroll it again."
        case .deviceLimit: "The connected account has reached its enrolled-device limit."
        case .challengeExpired: "The device challenge expired. Try again."
        case .executionJobExpired: "The device request and its receipt have expired."
        case .executionResultRejected: "The connection service could not accept the device's result. Check the operation before retrying."
        case .busy: "The iCloud connection is busy. Try again shortly."
        case .serviceUnavailable: "The iCloud connection service is unavailable."
        case .networkUnavailable: "The iCloud connection could not be reached. Try again."
        case .cancelled: "The iCloud connection change was cancelled."
        }
    }

    static func sanitized(_ error: Error) -> Self {
        if let known = error as? Self { return known }
        if error is CancellationError { return .cancelled }
        return .serviceUnavailable
    }
}

/// The local enrollment record is device-only. Pending enrollment survives an
/// interrupted finish, and pending revocation disables renewal immediately.
struct ICloudRenewalEnrollment: Codable, Equatable, Sendable {
    var deviceID: String
    var apiToken: String
    // Bind this enrollment locally to the native Apple owner as well as its
    // server-side owner pin. Only a fingerprint is retained.
    var ownerFingerprint: String
    var state: ICloudRenewalState
    var lastRenewedAt: Date?
    // Only the non-secret expiry is retained, to avoid losing a signing key
    // while an interrupted enrollment finish may still authorize its device.
    var pendingExpiresAt: Date? = nil

    var status: ICloudRenewalStatus {
        .init(state: state, deviceID: deviceID, lastRenewedAt: lastRenewedAt)
    }

    var valid: Bool {
        ICloudRenewalWire.isHexID(deviceID)
            && ICloudRenewalWire.validAPIIdentifier(apiToken)
            && ICloudRenewalWire.isHexID(ownerFingerprint)
            && state != .notEnrolled
            && (state != .pendingEnrollment || pendingExpiresAt != nil)
    }
}

protocol ICloudRenewalStateStore: Sendable {
    func load() async throws -> ICloudRenewalEnrollment?
    func save(_ enrollment: ICloudRenewalEnrollment) async throws
    func delete() async throws
}

protocol ICloudRenewalSigningIdentity: Sendable {
    /// Creates a device-local identity only during enrollment.
    func preparePublicKey() async throws -> Data
    func existingPublicKey() async throws -> Data
    /// Signs with the existing identity. Never creates a replacement key.
    func sign(_ message: Data) async throws -> Data
    func delete() async throws
}

protocol ICloudRenewalTokenProvider: Sendable {
    func currentOwnerFingerprint() async throws -> String
    func fetchWebToken(apiToken: String, expectedOwnerFingerprint: String) async throws -> String
}

enum ICloudRenewalEndpoint: String, Sendable {
    case enrollStart = "/icloud/device/enroll/start"
    case enrollFinish = "/icloud/device/enroll/finish"
    case challenge = "/icloud/device/challenge"
    case renew = "/icloud/device/renew"
    case revoke = "/icloud/device/revoke"
    case executionEnrollStart = "/icloud/execution/enroll/start"
    case executionEnrollFinish = "/icloud/execution/enroll/finish"
    case executionChallenge = "/icloud/execution/challenge"
    case executionPoll = "/icloud/execution/poll"
    case executionComplete = "/icloud/execution/complete"
    case executionRevoke = "/icloud/execution/revoke"
}

protocol ICloudRenewalTransport: Sendable {
    func post(_ endpoint: ICloudRenewalEndpoint, body: Data) async throws -> Data
}

/// Serialize live operations across controllers for the same product in this
/// process, including actor reentrancy while the user switches app scenes.
actor ICloudRenewalOperationGate {
    static let live = ICloudRenewalOperationGate()
    static let execution = ICloudRenewalOperationGate()
    private var occupied: Set<ICloudRenewalProduct> = []

    func acquire(_ product: ICloudRenewalProduct) throws {
        guard occupied.insert(product).inserted else { throw ICloudRenewalError.operationInProgress }
    }

    func release(_ product: ICloudRenewalProduct) { occupied.remove(product) }
}

/// Explicit foreground/manually invoked enrollment and authorization-renewal
/// client. No background task, timer, token cache, or product-data access.
public actor ICloudDeviceRenewalClient {
    private let product: ICloudRenewalProduct
    private let transport: any ICloudRenewalTransport
    private let tokenProvider: any ICloudRenewalTokenProvider
    private let identity: any ICloudRenewalSigningIdentity
    private let store: any ICloudRenewalStateStore
    private let gate: ICloudRenewalOperationGate
    private let now: @Sendable () -> Date

    public init(product: ICloudRenewalProduct) {
        self.product = product
        transport = ICloudRenewalHTTPTransport(product: product)
        tokenProvider = ICloudRenewalCloudKitTokenProvider(product: product)
        identity = ICloudRenewalKeychainIdentity(product: product)
        store = ICloudRenewalKeychainStateStore(product: product)
        gate = .live
        now = { Date() }
    }

    init(product: ICloudRenewalProduct, transport: any ICloudRenewalTransport,
         tokenProvider: any ICloudRenewalTokenProvider, identity: any ICloudRenewalSigningIdentity,
         store: any ICloudRenewalStateStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.product = product
        self.transport = transport
        self.tokenProvider = tokenProvider
        self.identity = identity
        self.store = store
        self.now = now
        gate = ICloudRenewalOperationGate()
    }

    public func status() async throws -> ICloudRenewalStatus {
        do { return try await storedEnrollment()?.status ?? .notEnrolled }
        catch { throw ICloudRenewalError.sanitized(error) }
    }

    public func enroll(ticket: String, name: String, confirmed: Bool) async throws -> ICloudRenewalStatus {
        guard confirmed else { throw ICloudRenewalError.confirmationRequired }
        let ticket = ticket.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ICloudRenewalWire.isHexID(ticket) else { throw ICloudRenewalError.invalidTicket }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, trimmedName.utf16.count <= 80,
              !trimmedName.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ICloudRenewalError.invalidDeviceName
        }
        return try await exclusive {
            let existing = try await storedEnrollment()
            if existing?.state == .enrolled { throw ICloudRenewalError.alreadyEnrolled }
            if existing?.state == .revocationPending { throw ICloudRenewalError.revocationPending }

            let ownerFingerprint = try await tokenProvider.currentOwnerFingerprint()
            guard ICloudRenewalWire.isHexID(ownerFingerprint) else { throw ICloudRenewalError.appleAccountUnavailable }
            if let existing, existing.ownerFingerprint != ownerFingerprint { throw ICloudRenewalError.accountMismatch }

            let publicKey: Data
            if existing == nil {
                publicKey = try await identity.preparePublicKey()
            } else {
                publicKey = try await identity.existingPublicKey()
            }
            guard publicKey.count == 65, publicKey.first == 4,
                  (try? P256.Signing.PublicKey(x963Representation: publicKey)) != nil else {
                throw ICloudRenewalError.secureIdentityUnavailable
            }
            try Task.checkCancellation()
            let started: EnrollmentStarted = try await request(.enrollStart, EnrollmentStart(
                ticket: ticket, publicKey: publicKey.base64URL, name: trimmedName
            ))
            guard ICloudRenewalWire.isHexID(started.deviceId), ICloudRenewalWire.isHexID(started.challenge),
                  ICloudRenewalWire.validAPIIdentifier(started.apiToken) else { throw ICloudRenewalError.invalidResponse }
            let window = try challengeWindow(expiresAt: started.expiresAt, serverNow: started.serverNow, maximumLifetime: 600)
            if let existing, existing.deviceID != started.deviceId || existing.apiToken != started.apiToken {
                // An unknown finish result may already be an active device.
                // Do not replace it with a different enrollment.
                throw ICloudRenewalError.pendingEnrollment
            }

            var pending = ICloudRenewalEnrollment(deviceID: started.deviceId, apiToken: started.apiToken,
                                                  ownerFingerprint: ownerFingerprint, state: .pendingEnrollment, lastRenewedAt: nil,
                                                  pendingExpiresAt: window.localExpiry)
            // Store the key-bound metadata before submitting finish. A lost
            // acknowledgement can be recovered by a fresh signed renewal.
            try await store.save(pending)
            let token = try await freshToken(enrollment: pending, window: window)
            let signature = try await signed(purpose: "enroll", deviceID: pending.deviceID,
                                             challenge: started.challenge, webToken: token)
            try window.requireUnexpired()
            let finished: EnrollmentFinished = try await request(.enrollFinish, EnrollmentFinish(
                ticket: ticket, deviceId: pending.deviceID, challenge: started.challenge,
                webToken: token, signature: signature
            ))
            guard finished.deviceId == pending.deviceID else { throw ICloudRenewalError.invalidResponse }
            pending.state = .enrolled
            pending.pendingExpiresAt = nil
            pending.lastRenewedAt = renewalDate(finished.renewedAt)
            try await store.save(pending)
            return pending.status
        }
    }

    /// Recover an interrupted enrollment or renew an existing opted-in device.
    public func renew() async throws -> ICloudRenewalStatus {
        try await exclusive { try await renewStored() }
    }

    /// Suitable for the app's active-scene callback. The caller controls when
    /// the app is foregrounded; this client never schedules renewal itself.
    public func renewIfNeeded(minimumInterval: TimeInterval = 300) async throws -> ICloudRenewalStatus {
        try await exclusive {
            guard minimumInterval.isFinite, minimumInterval >= 0 else { throw ICloudRenewalError.invalidResponse }
            guard let enrolled = try await storedEnrollment() else { return .notEnrolled }
            guard enrolled.state != .revocationPending else { return enrolled.status }
            if enrolled.state == .enrolled, let renewedAt = enrolled.lastRenewedAt {
                let elapsed = now().timeIntervalSince(renewedAt)
                if elapsed >= 0, elapsed < minimumInterval {
                    do {
                        try await requireCurrentOwner(enrolled)
                    } catch let error as ICloudRenewalError where
                        [.networkUnavailable, .serviceUnavailable, .busy].contains(error) {
                        // There is no renewal due. A transient Apple lookup
                        // failure does not erase a recent local receipt, and
                        // no Apple token or companion request is made.
                    }
                    return enrolled.status
                }
            }
            return try await renewStored()
        }
    }

    /// Prevent further local renewal before requesting server revocation. A
    /// network failure leaves a retryable, locally disabled revocation state.
    public func revoke(confirmed: Bool) async throws -> ICloudRenewalStatus {
        guard confirmed else { throw ICloudRenewalError.confirmationRequired }
        return try await exclusive {
            guard var enrolled = try await storedEnrollment() else { return .notEnrolled }
            enrolled.state = .revocationPending
            try await store.save(enrolled)
            let challenge: ValidatedChallenge
            do {
                challenge = try await fetchChallenge(deviceID: enrolled.deviceID, purpose: "revoke")
            } catch ICloudRenewalError.deviceNotAuthorized {
                // Even after a lost finish response, never discard the key
                // while the earlier enrollment may still be accepted.
                try requireMissingDeviceDefinitive(enrolled)
                try await clearLocalEnrollment()
                return .notEnrolled
            }
            let signature = try await signed(purpose: "revoke", deviceID: enrolled.deviceID,
                                             challenge: challenge.challenge, webToken: "")
            try challenge.window.requireUnexpired()
            let response: Revoked = try await request(.revoke, Revoke(
                deviceId: enrolled.deviceID, challenge: challenge.challenge, signature: signature
            ))
            guard response.revoked else { throw ICloudRenewalError.invalidResponse }
            try await clearLocalEnrollment()
            return .notEnrolled
        }
    }

    private func renewStored() async throws -> ICloudRenewalStatus {
        guard var enrolled = try await storedEnrollment() else { throw ICloudRenewalError.enrollmentRequired }
        guard enrolled.state != .revocationPending else { throw ICloudRenewalError.revocationPending }
        try await requireCurrentOwner(enrolled)
        let challenge: ValidatedChallenge
        do {
            challenge = try await fetchChallenge(deviceID: enrolled.deviceID, purpose: "renew")
        } catch ICloudRenewalError.deviceNotAuthorized {
            // Only challenge rejection after the pending enrollment window
            // proves that no authorized or still-finalizing device exists.
            try requireMissingDeviceDefinitive(enrolled)
            try await clearLocalEnrollment()
            throw ICloudRenewalError.deviceNotAuthorized
        }
        _ = try await identity.existingPublicKey()
        let token = try await freshToken(enrollment: enrolled, window: challenge.window)
        let signature = try await signed(purpose: "renew", deviceID: enrolled.deviceID,
                                         challenge: challenge.challenge, webToken: token)
        try challenge.window.requireUnexpired()
        let response: Renewed = try await request(.renew, Renew(
            deviceId: enrolled.deviceID, challenge: challenge.challenge, webToken: token, signature: signature
        ))
        enrolled.state = .enrolled
        enrolled.pendingExpiresAt = nil
        enrolled.lastRenewedAt = renewalDate(response.renewedAt)
        try await store.save(enrolled)
        return enrolled.status
    }

    private func storedEnrollment() async throws -> ICloudRenewalEnrollment? {
        do {
            guard let value = try await store.load() else { return nil }
            guard value.valid else { throw ICloudRenewalError.secureStorageUnavailable }
            return value
        } catch let error as ICloudRenewalError { throw error }
        catch { throw ICloudRenewalError.secureStorageUnavailable }
    }

    private func requireMissingDeviceDefinitive(_ enrollment: ICloudRenewalEnrollment) throws {
        // Enrollment may finish at the end of a 60s server lease. Allow
        // additional clock skew before discarding its key; the companion
        // also returns busy for pending tickets and claimed enrollment leases.
        if let expiry = enrollment.pendingExpiresAt, expiry.addingTimeInterval(180) > now() {
            throw ICloudRenewalError.pendingEnrollment
        }
    }

    private func clearLocalEnrollment() async throws {
        // This method is called only after verified absence/revocation.
        try await identity.delete()
        try await store.delete()
    }

    private func fetchChallenge(deviceID: String, purpose: String) async throws -> ValidatedChallenge {
        let response: Challenge = try await request(.challenge, ChallengeRequest(deviceId: deviceID, purpose: purpose))
        guard ICloudRenewalWire.validChallenge(response.challenge) else { throw ICloudRenewalError.invalidResponse }
        let window = try challengeWindow(expiresAt: response.expiresAt, serverNow: response.serverNow, maximumLifetime: 300)
        return ValidatedChallenge(challenge: response.challenge, window: window)
    }

    private func requireCurrentOwner(_ enrollment: ICloudRenewalEnrollment) async throws {
        guard try await tokenProvider.currentOwnerFingerprint() == enrollment.ownerFingerprint else {
            throw ICloudRenewalError.accountMismatch
        }
        try Task.checkCancellation()
    }

    private func freshToken(enrollment: ICloudRenewalEnrollment, window: ChallengeWindow) async throws -> String {
        try window.requireUnexpired()
        let token = try await tokenProvider.fetchWebToken(apiToken: enrollment.apiToken,
                                                          expectedOwnerFingerprint: enrollment.ownerFingerprint)
        try Task.checkCancellation()
        try window.requireUnexpired()
        guard !token.isEmpty, token.utf16.count <= 8192 else { throw ICloudRenewalError.appleAuthorizationRequired }
        return token
    }

    private func signed(purpose: String, deviceID: String, challenge: String, webToken: String) async throws -> String {
        let data = ICloudRenewalWire.signedMessage(product: product, purpose: purpose, deviceID: deviceID,
                                                  challenge: challenge, webToken: webToken)
        let signature = try await identity.sign(data)
        guard signature.count == 64 else { throw ICloudRenewalError.secureIdentityUnavailable }
        try Task.checkCancellation()
        return signature.base64URL
    }

    private func challengeWindow(expiresAt: Date, serverNow: Date, maximumLifetime: TimeInterval) throws -> ChallengeWindow {
        let lifetime = expiresAt.timeIntervalSince(serverNow)
        guard lifetime > 0 else { throw ICloudRenewalError.challengeExpired }
        guard lifetime <= maximumLifetime + 1 else { throw ICloudRenewalError.invalidResponse }
        // The server validates the actual expiry. Use its relative lifetime
        // and a monotonic local deadline here, so device wall-clock changes
        // cannot reject a valid challenge or extend a local token attempt.
        return ChallengeWindow(deadline: ContinuousClock.now.advanced(by: .seconds(lifetime)),
                               localExpiry: now().addingTimeInterval(lifetime))
    }

    private func renewalDate(_ date: Date) -> Date {
        // The server has already committed this operation. A skewed device
        // clock must not turn its successful receipt into a local failure.
        let receivedAt = now()
        return abs(date.timeIntervalSince(receivedAt)) <= 300 ? min(date, receivedAt) : receivedAt
    }

    private func request<Input: Encodable, Output: Decodable>(_ endpoint: ICloudRenewalEndpoint, _ input: Input) async throws -> Output {
        try Task.checkCancellation()
        let body = try JSONEncoder().encode(input)
        let data = try await transport.post(endpoint, body: body)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let date = formatter.date(from: value) else { throw ICloudRenewalError.invalidResponse }
            return date
        }
        do { return try decoder.decode(Output.self, from: data) }
        catch { throw ICloudRenewalError.invalidResponse }
    }

    private func exclusive(_ operation: () async throws -> ICloudRenewalStatus) async throws -> ICloudRenewalStatus {
        try await gate.acquire(product)
        do {
            try Task.checkCancellation()
            let result = try await operation()
            await gate.release(product)
            return result
        } catch {
            await gate.release(product)
            throw ICloudRenewalError.sanitized(error)
        }
    }
}

/// Design-neutral native UI state. Each app owns its explicit consent UI and
/// chooses when to call the active-scene renewal method.
@MainActor
@Observable
public final class ICloudDeviceRenewalController {
    public private(set) var status: ICloudRenewalStatus = .notEnrolled
    public private(set) var isBusy = false
    public private(set) var lastError: ICloudRenewalError?
    private let client: ICloudDeviceRenewalClient
    @ObservationIgnored private var activeOperation: Task<ICloudRenewalStatus, any Error>?

    public init(product: ICloudRenewalProduct) { client = ICloudDeviceRenewalClient(product: product) }
    init(client: ICloudDeviceRenewalClient) { self.client = client }

    /// Call when the app leaves the active scene or loses its local account
    /// authorization. An interrupted operation retains its durable recovery
    /// state, and no new token will be sent after cancellation is observed.
    public func cancelCurrentOperation() { activeOperation?.cancel() }

    public func refreshStatus() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            status = try await client.status()
            lastError = nil
        } catch { lastError = ICloudRenewalError.sanitized(error) }
    }

    @discardableResult
    public func enroll(ticket: String, name: String, confirmed: Bool) async -> Bool {
        await perform { [client] in try await client.enroll(ticket: ticket, name: name, confirmed: confirmed) }
    }

    @discardableResult
    public func renew() async -> Bool { await perform { [client] in try await client.renew() } }

    @discardableResult
    public func renewIfNeeded(minimumInterval: TimeInterval = 300) async -> Bool {
        await perform(reportBusy: false) { [client] in try await client.renewIfNeeded(minimumInterval: minimumInterval) }
    }

    @discardableResult
    public func revoke(confirmed: Bool) async -> Bool {
        await perform { [client] in try await client.revoke(confirmed: confirmed) }
    }

    private func perform(reportBusy: Bool = true, _ operation: @escaping @MainActor @Sendable () async throws -> ICloudRenewalStatus) async -> Bool {
        guard !isBusy else {
            if reportBusy { lastError = .operationInProgress }
            return false
        }
        isBusy = true
        let task = Task { try await operation() }
        activeOperation = task
        defer {
            activeOperation = nil
            isBusy = false
        }
        do {
            status = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            lastError = nil
            return true
        } catch {
            lastError = ICloudRenewalError.sanitized(error)
            if let current = try? await client.status() { status = current }
            return false
        }
    }
}

enum ICloudRenewalWire {
    static func isHexID(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func validAPIIdentifier(_ value: String) -> Bool {
        (1...1024).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    static func validChallenge(_ value: String) -> Bool {
        (1...256).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    static func signedMessage(product: ICloudRenewalProduct, purpose: String, deviceID: String,
                              challenge: String, webToken: String,
                              domain: String = "fleet-icloud-device-v1") -> Data {
        let hash = SHA256.hash(data: Data(webToken.utf8)).map { String(format: "%02x", $0) }.joined()
        return Data([domain, product.rawValue, purpose, deviceID, challenge, hash].joined(separator: "\n").utf8)
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

private struct EnrollmentStart: Encodable {
    let ticket: String
    let publicKey: String
    let name: String
}

private struct EnrollmentStarted: Decodable {
    let deviceId: String
    let challenge: String
    let expiresAt: Date
    let serverNow: Date
    let apiToken: String
}

private struct EnrollmentFinish: Encodable {
    let ticket: String
    let deviceId: String
    let challenge: String
    let webToken: String
    let signature: String
}

private struct EnrollmentFinished: Decodable {
    let deviceId: String
    let renewedAt: Date
}

private struct ChallengeRequest: Encodable {
    let deviceId: String
    let purpose: String
}

private struct Challenge: Decodable {
    let challenge: String
    let expiresAt: Date
    let serverNow: Date
}

private struct ChallengeWindow {
    let deadline: ContinuousClock.Instant
    let localExpiry: Date

    func requireUnexpired() throws {
        guard ContinuousClock.now < deadline else { throw ICloudRenewalError.challengeExpired }
    }
}

private struct ValidatedChallenge {
    let challenge: String
    let window: ChallengeWindow
}

private struct Renew: Encodable {
    let deviceId: String
    let challenge: String
    let webToken: String
    let signature: String
}

private struct Renewed: Decodable {
    let renewedAt: Date
}

private struct Revoke: Encodable {
    let deviceId: String
    let challenge: String
    let signature: String
}

private struct Revoked: Decodable {
    let revoked: Bool
}
#endif
