#if os(iOS) || os(macOS) || os(watchOS)
import CryptoKit
import Darwin
import Foundation
import Observation

/// A short-lived, device-bound semantic request. The app decides which tools
/// it can execute, and validates the arguments against its own native model.
public struct ICloudExecutionJob: Codable, Equatable, Sendable {
    public let jobId: String
    public let claimId: String
    public let tool: String
    public let argsJSON: String
    /// Deadline relative to the device clock when delivered to product code.
    /// Check it again immediately before an otherwise authorized mutation.
    public let expiresAt: Date
    /// Set only by the local SDK after it verifies the enrolled owner. This
    /// property is excluded from the wire representation and never reported.
    public private(set) var verifiedOwnerFingerprint: String? = nil

    private enum CodingKeys: String, CodingKey { case jobId, claimId, tool, argsJSON, expiresAt }

    public init(jobId: String, claimId: String, tool: String, argsJSON: String, expiresAt: Date,
                verifiedOwnerFingerprint: String? = nil) {
        self.jobId = jobId
        self.claimId = claimId
        self.tool = tool
        self.argsJSON = argsJSON
        self.expiresAt = expiresAt
        self.verifiedOwnerFingerprint = verifiedOwnerFingerprint
    }
}

public enum ICloudExecutionDisposition: String, Codable, Sendable {
    case read, applied, rejected, indeterminate
}

/// Report a read or a confirmed native commit, an explicit rejection, or an
/// operation whose effect could not be established. Never equate a claim with
/// a completed write. Product result JSON is validated and bounded again at
/// the companion.
public struct ICloudExecutionOutcome: Codable, Equatable, Sendable {
    public let state: ICloudExecutionDisposition
    public let resultJSON: String?
    public let errorCode: String?

    public init(state: ICloudExecutionDisposition, resultJSON: String? = nil, errorCode: String? = nil) {
        self.state = state
        self.resultJSON = resultJSON
        self.errorCode = errorCode
    }

    fileprivate var valid: Bool {
        if let errorCode, !ICloudExecutionWire.validTool(errorCode) { return false }
        if let resultJSON, !ICloudExecutionWire.validObject(resultJSON) { return false }
        switch state {
        case .read, .applied: return resultJSON != nil && errorCode == nil
        case .rejected: return errorCode != nil
        case .indeterminate: return resultJSON == nil && errorCode != nil
        }
    }
}

/// The only retained job state on a device. Reserve before invoking product
/// code, persist the outcome before acknowledging. A lost/interrupted receipt
/// is replayed; an interrupted reservation is never re-executed.
struct ICloudExecutionReservation: Codable, Equatable, Sendable {
    let deviceID: String
    let jobId: String
    let claimId: String
    var outcome: ICloudExecutionOutcome?

    var valid: Bool {
        ICloudRenewalWire.isHexID(deviceID) && ICloudRenewalWire.isHexID(jobId)
            && ICloudRenewalWire.isHexID(claimId) && (outcome?.valid ?? true)
    }
}

protocol ICloudExecutionReceiptStore: Sendable {
    func load() async throws -> ICloudExecutionReservation?
    func save(_ reservation: ICloudExecutionReservation) async throws
    func delete() async throws
}

/// macOS can launch multiple instances of an app. Each shares its device
/// Keychain items; protect the one-claim receipt slot across app processes as
/// well as across controllers within one process. The lock contains no data.
struct ICloudExecutionProcessLock: Sendable {
    var directory: URL? = nil

    func acquire(product: ICloudRenewalProduct) throws -> Int32 {
        let root = try directory ?? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                            appropriateFor: nil, create: true)
            .appending(path: "PersonalSyncKitDeviceExecution", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = root.appending(path: product.rawValue + ".lock")
        let descriptor = Darwin.open(file.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw ICloudRenewalError.secureStorageUnavailable }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK || errno == EAGAIN
            _ = Darwin.close(descriptor)
            throw busy ? ICloudRenewalError.operationInProgress : ICloudRenewalError.secureStorageUnavailable
        }
        return descriptor
    }

    static func release(_ descriptor: Int32) { _ = Darwin.close(descriptor) }
}

enum ICloudExecutionWire {
    // Keep the envelope below the existing 32 KiB HTTP transport cap even
    // after JSON escaping. The companion enforces the same object limits.
    static let maxObjectBytes = 12_000

    static func validTool(_ value: String) -> Bool {
        (1...80).contains(value.utf8.count) && value.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 95
        }
    }

    static func validObject(_ value: String) -> Bool {
        guard value.utf8.count <= maxObjectBytes else { return false }
        return (try? JSONSerialization.jsonObject(with: Data(value.utf8))) is [String: Any]
    }

    static func signedMessage(product: ICloudRenewalProduct, purpose: String, deviceID: String,
                              challenge: String, payload: String) -> Data {
        ICloudRenewalWire.signedMessage(product: product, purpose: purpose, deviceID: deviceID,
                                       challenge: challenge, webToken: payload, domain: "fleet-icloud-execution-v1")
    }

    static func jsonString(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        guard let string = String(data: data, encoding: .utf8) else { throw ICloudRenewalError.invalidResponse }
        return string
    }
}

/// No token from native enrollment is retained or used to authorize a server's
/// private CloudKit access. The companion uses it only once to identify the
/// already pinned Apple owner. Execution uses a distinct device identity.
actor ICloudDeviceExecutionClient {
    private let product: ICloudRenewalProduct
    private let transport: any ICloudRenewalTransport
    private let tokenProvider: any ICloudRenewalTokenProvider
    private let identity: any ICloudRenewalSigningIdentity
    private let store: any ICloudRenewalStateStore
    private let receipts: any ICloudExecutionReceiptStore
    private let gate: ICloudRenewalOperationGate
    private let processLock: ICloudExecutionProcessLock?
    private let now: @Sendable () -> Date

    init(product: ICloudRenewalProduct) {
        self.product = product
        transport = ICloudRenewalHTTPTransport(product: product)
        tokenProvider = ICloudRenewalCloudKitTokenProvider(product: product)
        identity = ICloudRenewalKeychainIdentity(product: product, namespace: "icloud-execution")
        store = ICloudRenewalKeychainStateStore(product: product, namespace: "icloud-execution")
        receipts = ICloudExecutionKeychainReceiptStore(product: product)
        gate = .execution
        processLock = ICloudExecutionProcessLock()
        now = { Date() }
    }

    init(product: ICloudRenewalProduct, transport: any ICloudRenewalTransport,
         tokenProvider: any ICloudRenewalTokenProvider, identity: any ICloudRenewalSigningIdentity,
         store: any ICloudRenewalStateStore, receipts: any ICloudExecutionReceiptStore,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.product = product
        self.transport = transport
        self.tokenProvider = tokenProvider
        self.identity = identity
        self.store = store
        self.receipts = receipts
        self.now = now
        gate = ICloudRenewalOperationGate()
        processLock = nil
    }

    func status() async throws -> ICloudRenewalStatus {
        try await enrollment()?.status ?? .notEnrolled
    }

    func enroll(ticket: String, name: String, confirmed: Bool) async throws -> ICloudRenewalStatus {
        guard confirmed else { throw ICloudRenewalError.confirmationRequired }
        let ticket = ticket.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ICloudRenewalWire.isHexID(ticket) else { throw ICloudRenewalError.invalidTicket }
        guard !name.isEmpty, name.utf16.count <= 80,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ICloudRenewalError.invalidDeviceName
        }
        return try await exclusive {
            let existing = try await enrollment()
            if existing?.state == .enrolled { throw ICloudRenewalError.alreadyEnrolled }
            if existing?.state == .revocationPending { throw ICloudRenewalError.revocationPending }
            let owner = try await tokenProvider.currentOwnerFingerprint()
            guard ICloudRenewalWire.isHexID(owner) else { throw ICloudRenewalError.appleAccountUnavailable }
            if let existing, existing.ownerFingerprint != owner { throw ICloudRenewalError.accountMismatch }
            let publicKey = try await (existing == nil ? identity.preparePublicKey() : identity.existingPublicKey())
            guard publicKey.count == 65, publicKey.first == 4,
                  (try? P256.Signing.PublicKey(x963Representation: publicKey)) != nil else {
                throw ICloudRenewalError.secureIdentityUnavailable
            }
            let started: Started = try await request(.executionEnrollStart,
                                                     Start(ticket: ticket, publicKey: publicKey.base64URL, name: name))
            guard ICloudRenewalWire.isHexID(started.deviceId), ICloudRenewalWire.isHexID(started.challenge),
                  ICloudRenewalWire.validAPIIdentifier(started.apiToken) else { throw ICloudRenewalError.invalidResponse }
            let window = try window(expiresAt: started.expiresAt, serverNow: started.serverNow, maximum: 600)
            if let existing, existing.deviceID != started.deviceId || existing.apiToken != started.apiToken {
                throw ICloudRenewalError.pendingEnrollment
            }
            var pending = ICloudRenewalEnrollment(deviceID: started.deviceId, apiToken: started.apiToken,
                                                  ownerFingerprint: owner, state: .pendingEnrollment,
                                                  lastRenewedAt: nil, pendingExpiresAt: window.localExpiry)
            try await store.save(pending)
            let token = try await tokenProvider.fetchWebToken(apiToken: pending.apiToken, expectedOwnerFingerprint: owner)
            guard !token.isEmpty, token.utf16.count <= 8192 else { throw ICloudRenewalError.appleAuthorizationRequired }
            try window.check()
            try await requireOwner(pending)
            let signature = try await sign(purpose: "enroll", deviceID: pending.deviceID, challenge: started.challenge, payload: token)
            try window.check()
            let finished: Finished = try await request(.executionEnrollFinish,
                                                        Finish(ticket: ticket, deviceId: pending.deviceID, challenge: started.challenge,
                                                               webToken: token, signature: signature))
            guard finished.deviceId == pending.deviceID else { throw ICloudRenewalError.invalidResponse }
            pending.state = .enrolled
            pending.pendingExpiresAt = nil
            pending.lastRenewedAt = now()
            try await store.save(pending)
            return pending.status
        }
    }

    func poll(capabilities: [String], execute: @escaping @MainActor @Sendable (ICloudExecutionJob) async -> ICloudExecutionOutcome) async throws -> ICloudRenewalStatus {
        guard !capabilities.isEmpty, capabilities.count <= 64,
              capabilities.allSatisfy(ICloudExecutionWire.validTool) else { throw ICloudRenewalError.invalidResponse }
        return try await exclusive {
            guard var device = try await enrollment() else { return .notEnrolled }
            guard device.state != .revocationPending else { return device.status }
            try await requireOwner(device)
            let payload = try ICloudExecutionWire.jsonString(Poll(capabilities: Array(Set(capabilities)).sorted()))
            let reply: Polled
            do {
                try await flushReceipt(device)
                reply = try await signedRequest(.executionPoll, purpose: "poll", device: device, payload: payload)
            } catch ICloudRenewalError.deviceNotAuthorized {
                if let expiry = device.pendingExpiresAt, expiry.addingTimeInterval(180) > now() {
                    throw ICloudRenewalError.pendingEnrollment
                }
                // No further claims after a definitive authorization failure.
                // Preserve the key until explicit revocation confirms absence.
                device.state = .revocationPending
                try await store.save(device)
                throw ICloudRenewalError.deviceNotAuthorized
            }
            let expiry = reply.job.flatMap { try? window(expiresAt: $0.expiresAt, serverNow: reply.serverNow, maximum: 300) }
            device.lastRenewedAt = now()
            device.pendingExpiresAt = nil
            device.state = .enrolled
            try await store.save(device)
            guard let job = reply.job else { return device.status }
            guard ICloudRenewalWire.isHexID(job.jobId), ICloudRenewalWire.isHexID(job.claimId),
                  ICloudExecutionWire.validTool(job.tool), ICloudExecutionWire.validObject(job.argsJSON) else {
                throw ICloudRenewalError.invalidResponse
            }
            var reservation = ICloudExecutionReservation(deviceID: device.deviceID, jobId: job.jobId, claimId: job.claimId)
            // Once reserved, even a crash or cancellation before the app
            // finishes has an explicit indeterminate receipt on next poll.
            try await receipts.save(reservation)
            if !capabilities.contains(job.tool) {
                reservation.outcome = .init(state: .rejected, errorCode: "unsupported_tool")
            } else if let expiry {
                do {
                    try await requireOwner(device)
                    try expiry.check()
                } catch {
                    reservation.outcome = .init(state: .rejected, errorCode: preExecutionError(error))
                    try await receipts.save(reservation)
                    throw error
                }
                let localJob = ICloudExecutionJob(jobId: job.jobId, claimId: job.claimId, tool: job.tool,
                                                  argsJSON: job.argsJSON, expiresAt: expiry.localExpiry,
                                                  verifiedOwnerFingerprint: device.ownerFingerprint)
                let outcome = await execute(localJob)
                reservation.outcome = try boundedOutcome(outcome, reservation: reservation)
            } else {
                reservation.outcome = .init(state: .rejected, errorCode: "job_expired")
            }
            // Preserve the exact outcome even if cancellation happened inside
            // the native operation. Never retry product code to recover it.
            try await receipts.save(reservation)
            try await requireOwner(device)
            try await flushReceipt(device)
            return device.status
        }
    }

    func revoke(confirmed: Bool) async throws -> ICloudRenewalStatus {
        guard confirmed else { throw ICloudRenewalError.confirmationRequired }
        return try await exclusive {
            guard var device = try await enrollment() else { return .notEnrolled }
            device.state = .revocationPending
            try await store.save(device)
            // Local consent is disabled first. If the original owner remains
            // available, try to deliver any already committed receipt before
            // revoking the remote identity. Failure never prevents revocation.
            try? await flushReceipt(device)
            do {
                let response: Revoked = try await signedRequest(.executionRevoke, purpose: "revoke", device: device, payload: "{}")
                guard response.revoked else { throw ICloudRenewalError.invalidResponse }
            } catch ICloudRenewalError.deviceNotAuthorized {
                if let expiry = device.pendingExpiresAt, expiry.addingTimeInterval(180) > now() {
                    throw ICloudRenewalError.pendingEnrollment
                }
            }
            try await receipts.delete()
            try await identity.delete()
            try await store.delete()
            return .notEnrolled
        }
    }

    private func flushReceipt(_ device: ICloudRenewalEnrollment) async throws {
        guard var reservation = try await receipts.load() else { return }
        guard reservation.valid, reservation.deviceID == device.deviceID else { throw ICloudRenewalError.secureStorageUnavailable }
        if reservation.outcome == nil {
            reservation.outcome = .init(state: .indeterminate, errorCode: "interrupted_execution")
            try await receipts.save(reservation)
        }
        guard let outcome = reservation.outcome else { throw ICloudRenewalError.secureStorageUnavailable }
        try await requireOwner(device)
        do {
            try await deliverReceipt(outcome, reservation: reservation, device: device)
        } catch ICloudRenewalError.executionResultRejected {
            // The companion explicitly rejected this exact signed claim's
            // result. Replace it once with a conservative unconfirmed result,
            // never run the native operation again to manufacture new data.
            if outcome.state != .indeterminate || outcome.errorCode != "result_rejected" {
                let fallback = ICloudExecutionOutcome(state: .indeterminate, errorCode: "result_rejected")
                reservation.outcome = fallback
                try await receipts.save(reservation)
                do {
                    try await deliverReceipt(fallback, reservation: reservation, device: device)
                } catch ICloudRenewalError.executionResultRejected {
                    try await receipts.delete()
                    throw ICloudRenewalError.executionResultRejected
                }
            } else {
                try await receipts.delete()
                throw ICloudRenewalError.executionResultRejected
            }
        }
        try await receipts.delete()
    }

    private func deliverReceipt(_ outcome: ICloudExecutionOutcome, reservation: ICloudExecutionReservation,
                                device: ICloudRenewalEnrollment) async throws {
        let payload = try completionPayload(outcome, reservation: reservation)
        do {
            let reply: Accepted = try await signedRequest(.executionComplete, purpose: "complete", device: device, payload: payload)
            guard reply.accepted else { throw ICloudRenewalError.invalidResponse }
        } catch ICloudRenewalError.executionJobExpired {
            // This is a server-authenticated, exact claim expiry response.
            // The companion never reassigns expired claims. Drop the local
            // receipt so a long offline period cannot block future requests.
        }
    }

    private func preExecutionError(_ error: Error) -> String {
        switch ICloudRenewalError.sanitized(error) {
        case .accountMismatch: "account_mismatch"
        case .challengeExpired: "job_expired"
        case .cancelled: "cancelled"
        default: "owner_unavailable"
        }
    }

    private func completionPayload(_ outcome: ICloudExecutionOutcome, reservation: ICloudExecutionReservation) throws -> String {
        try ICloudExecutionWire.jsonString(Completion(jobId: reservation.jobId, claimId: reservation.claimId,
                                                     resultJSON: ICloudExecutionWire.jsonString(outcome)))
    }

    private func boundedOutcome(_ outcome: ICloudExecutionOutcome, reservation: ICloudExecutionReservation) throws -> ICloudExecutionOutcome {
        guard outcome.valid else { return .init(state: .indeterminate, errorCode: "invalid_device_result") }
        let payload = try completionPayload(outcome, reservation: reservation)
        // The result crosses two JSON string envelopes, so a raw byte limit
        // alone does not bound the encoded request. Check the worst valid
        // challenge and exact signature size before storing a receipt.
        let envelope = Signed(deviceId: reservation.deviceID, challenge: String(repeating: "a", count: 256),
                              payload: payload, signature: String(repeating: "a", count: 86))
        guard try JSONEncoder().encode(envelope).count <= 32_768 else {
            return .init(state: .indeterminate, errorCode: "result_too_large")
        }
        return outcome
    }

    private func enrollment() async throws -> ICloudRenewalEnrollment? {
        let value = try await store.load()
        guard value?.valid != false else { throw ICloudRenewalError.secureStorageUnavailable }
        return value
    }

    private func requireOwner(_ device: ICloudRenewalEnrollment) async throws {
        guard try await tokenProvider.currentOwnerFingerprint() == device.ownerFingerprint else {
            throw ICloudRenewalError.accountMismatch
        }
        try Task.checkCancellation()
    }

    private func sign(purpose: String, deviceID: String, challenge: String, payload: String) async throws -> String {
        let signature = try await identity.sign(ICloudExecutionWire.signedMessage(product: product, purpose: purpose,
                                                                                  deviceID: deviceID, challenge: challenge, payload: payload))
        guard signature.count == 64 else { throw ICloudRenewalError.secureIdentityUnavailable }
        try Task.checkCancellation()
        return signature.base64URL
    }

    private func signedRequest<Output: Decodable>(_ endpoint: ICloudRenewalEndpoint, purpose: String,
                                                  device: ICloudRenewalEnrollment, payload: String) async throws -> Output {
        let challenge: Challenge = try await request(.executionChallenge, ChallengeRequest(deviceId: device.deviceID, purpose: purpose))
        guard ICloudRenewalWire.validChallenge(challenge.challenge) else { throw ICloudRenewalError.invalidResponse }
        let valid = try window(expiresAt: challenge.expiresAt, serverNow: challenge.serverNow, maximum: 300)
        if purpose != "revoke" { try await requireOwner(device) }
        let signature = try await sign(purpose: purpose, deviceID: device.deviceID, challenge: challenge.challenge, payload: payload)
        try valid.check()
        return try await request(endpoint, Signed(deviceId: device.deviceID, challenge: challenge.challenge, payload: payload, signature: signature))
    }

    private func window(expiresAt: Date, serverNow: Date, maximum: TimeInterval) throws -> Window {
        let lifetime = expiresAt.timeIntervalSince(serverNow)
        guard lifetime > 0 else { throw ICloudRenewalError.challengeExpired }
        guard lifetime <= maximum + 1 else { throw ICloudRenewalError.invalidResponse }
        return .init(deadline: ContinuousClock.now.advanced(by: .seconds(lifetime)), localExpiry: now().addingTimeInterval(lifetime))
    }

    private func request<Input: Encodable, Output: Decodable>(_ endpoint: ICloudRenewalEndpoint, _ value: Input) async throws -> Output {
        try Task.checkCancellation()
        let body = try JSONEncoder().encode(value)
        guard body.count <= 32_768 else { throw ICloudRenewalError.invalidResponse }
        let data = try await transport.post(endpoint, body: body)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let date = formatter.date(from: text) else { throw ICloudRenewalError.invalidResponse }
            return date
        }
        do { return try decoder.decode(Output.self, from: data) }
        catch { throw ICloudRenewalError.invalidResponse }
    }

    private func exclusive(_ operation: () async throws -> ICloudRenewalStatus) async throws -> ICloudRenewalStatus {
        try await gate.acquire(product)
        do {
            try Task.checkCancellation()
            let status: ICloudRenewalStatus
            if let processLock {
                let descriptor = try processLock.acquire(product: product)
                defer { ICloudExecutionProcessLock.release(descriptor) }
                status = try await operation()
            } else {
                status = try await operation()
            }
            await gate.release(product)
            return status
        } catch {
            await gate.release(product)
            throw ICloudRenewalError.sanitized(error)
        }
    }

    private struct Start: Encodable { let ticket: String; let publicKey: String; let name: String }
    private struct Started: Decodable { let deviceId: String; let challenge: String; let expiresAt: Date; let serverNow: Date; let apiToken: String }
    private struct Finish: Encodable { let ticket: String; let deviceId: String; let challenge: String; let webToken: String; let signature: String }
    private struct Finished: Decodable { let deviceId: String; let renewedAt: Date }
    private struct ChallengeRequest: Encodable { let deviceId: String; let purpose: String }
    private struct Challenge: Decodable { let challenge: String; let expiresAt: Date; let serverNow: Date }
    private struct Signed: Encodable { let deviceId: String; let challenge: String; let payload: String; let signature: String }
    private struct Poll: Encodable { let capabilities: [String] }
    private struct Polled: Decodable { let serverNow: Date; let job: ICloudExecutionJob? }
    private struct Completion: Encodable { let jobId: String; let claimId: String; let resultJSON: String }
    private struct Accepted: Decodable { let accepted: Bool }
    private struct Revoked: Decodable { let revoked: Bool }
    private struct Window {
        let deadline: ContinuousClock.Instant
        let localExpiry: Date
        func check() throws {
            guard ContinuousClock.now < deadline else { throw ICloudRenewalError.challengeExpired }
            try Task.checkCancellation()
        }
    }
}

/// A design-neutral controller. The app owns consent UX and decides when it
/// is eligible to poll; this package never runs its own background schedule.
@MainActor @Observable
public final class ICloudDeviceExecutionController {
    public private(set) var status: ICloudRenewalStatus = .notEnrolled
    public private(set) var isBusy = false
    public private(set) var lastError: ICloudRenewalError?
    private let client: ICloudDeviceExecutionClient
    @ObservationIgnored private var operation: Task<ICloudRenewalStatus, any Error>?

    public init(product: ICloudRenewalProduct) { client = ICloudDeviceExecutionClient(product: product) }
    init(client: ICloudDeviceExecutionClient) { self.client = client }

    public func cancelCurrentOperation() { operation?.cancel() }

    public func refreshStatus() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do { status = try await client.status(); lastError = nil }
        catch { lastError = ICloudRenewalError.sanitized(error) }
    }

    @discardableResult
    public func enroll(ticket: String, name: String, confirmed: Bool) async -> Bool {
        await perform { [client] in try await client.enroll(ticket: ticket, name: name, confirmed: confirmed) }
    }

    @discardableResult
    public func poll(capabilities: [String], execute: @escaping @MainActor @Sendable (ICloudExecutionJob) async -> ICloudExecutionOutcome) async -> Bool {
        await perform { [client] in try await client.poll(capabilities: capabilities, execute: execute) }
    }

    @discardableResult
    public func revoke(confirmed: Bool) async -> Bool {
        await perform { [client] in try await client.revoke(confirmed: confirmed) }
    }

    private func perform(_ work: @escaping @MainActor @Sendable () async throws -> ICloudRenewalStatus) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        let task = Task { try await work() }
        operation = task
        defer { operation = nil; isBusy = false }
        do {
            status = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            lastError = nil
            return true
        } catch {
            lastError = ICloudRenewalError.sanitized(error)
            if let updated = try? await client.status() { status = updated }
            return false
        }
    }
}
#endif
