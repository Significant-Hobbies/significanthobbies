#if os(iOS) || os(macOS)
import CloudKit
import CryptoKit
import Foundation
import Testing
@testable import PersonalSyncKit

private actor RenewalStoreFixture: ICloudRenewalStateStore {
    private var enrollment: ICloudRenewalEnrollment?
    private(set) var writes: [ICloudRenewalEnrollment] = []

    init(_ enrollment: ICloudRenewalEnrollment? = nil) { self.enrollment = enrollment }
    func load() -> ICloudRenewalEnrollment? { enrollment }
    func save(_ value: ICloudRenewalEnrollment) {
        enrollment = value
        writes.append(value)
    }
    func delete() { enrollment = nil }
}

private actor RenewalIdentityFixture: ICloudRenewalSigningIdentity {
    private var key: P256.Signing.PrivateKey?
    private(set) var preparations = 0

    init(existing: Bool = false) {
        if existing { key = P256.Signing.PrivateKey() }
    }

    func preparePublicKey() -> Data {
        preparations += 1
        if key == nil { key = P256.Signing.PrivateKey() }
        return key!.publicKey.x963Representation
    }

    func existingPublicKey() throws -> Data {
        guard let key else { throw ICloudRenewalError.secureIdentityUnavailable }
        return key.publicKey.x963Representation
    }

    func sign(_ message: Data) throws -> Data {
        guard let key else { throw ICloudRenewalError.secureIdentityUnavailable }
        return try key.signature(for: message).rawRepresentation
    }

    func delete() { key = nil }
}

private let fixtureOwnerFingerprint = String(repeating: "d", count: 64)

private actor RenewalTokenFixture: ICloudRenewalTokenProvider {
    private var values: [String]
    private var owner = fixtureOwnerFingerprint
    private var lookupError: ICloudRenewalError?
    private(set) var apiIdentifiers: [String] = []

    init(_ values: [String]) { self.values = values }
    func currentOwnerFingerprint() throws -> String {
        if let lookupError { throw lookupError }
        return owner
    }
    func setLookupError(_ value: ICloudRenewalError?) { lookupError = value }
    func switchOwner(_ value: String) { owner = value }
    func fetchWebToken(apiToken: String, expectedOwnerFingerprint: String) throws -> String {
        guard owner == expectedOwnerFingerprint else { throw ICloudRenewalError.accountMismatch }
        apiIdentifiers.append(apiToken)
        guard !values.isEmpty else { throw ICloudRenewalError.appleAuthorizationRequired }
        return values.removeFirst()
    }
}

private actor RenewalTransportFixture: ICloudRenewalTransport {
    struct Call: Sendable {
        let endpoint: ICloudRenewalEndpoint
        let body: Data
    }
    struct Step: Sendable {
        let endpoint: ICloudRenewalEndpoint
        let outcome: Result<Data, ICloudRenewalError>

        init(_ endpoint: ICloudRenewalEndpoint, _ json: String) {
            self.endpoint = endpoint
            outcome = .success(Data(json.utf8))
        }

        init(_ endpoint: ICloudRenewalEndpoint, error: ICloudRenewalError) {
            self.endpoint = endpoint
            outcome = .failure(error)
        }
    }

    private var steps: [Step]
    private(set) var calls: [Call] = []

    init(_ steps: [Step]) { self.steps = steps }

    func post(_ endpoint: ICloudRenewalEndpoint, body: Data) throws -> Data {
        calls.append(.init(endpoint: endpoint, body: body))
        guard !steps.isEmpty, steps.first?.endpoint == endpoint else {
            Issue.record("Unexpected endpoint: \(endpoint.rawValue)")
            throw ICloudRenewalError.invalidResponse
        }
        return try steps.removeFirst().outcome.get()
    }
}


private actor BlockingRenewalTokenFixture: ICloudRenewalTokenProvider {
    let started: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation
    private var continuation: CheckedContinuation<Void, Never>?

    init() {
        let pair = AsyncStream<Void>.makeStream()
        started = pair.stream
        signal = pair.continuation
    }

    func currentOwnerFingerprint() -> String { fixtureOwnerFingerprint }
    func fetchWebToken(apiToken: String, expectedOwnerFingerprint: String) async -> String {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            signal.yield()
        }
        return "cancelled-fixture-token"
    }

    func release() {
        continuation?.resume()
        continuation = nil
        signal.finish()
    }
}


private final class RenewalHTTPProtocol: URLProtocol, @unchecked Sendable {
    private final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var response: (Int, String, Data)?
        private var capturedRequests: [URLRequest] = []

        func prepare(status: Int, mime: String, data: Data) {
            lock.lock()
            response = (status, mime, data)
            lock.unlock()
        }

        func take(_ request: URLRequest) -> (Int, String, Data)? {
            lock.lock()
            defer { lock.unlock() }
            capturedRequests.append(request)
            let result = response
            response = nil
            return result
        }

        func requests() -> [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return capturedRequests
        }
    }

    private static let fixture = Fixture()

    static func prepare(status: Int, mime: String, data: Data) {
        fixture.prepare(status: status, mime: mime, data: data)
    }

    static var requests: [URLRequest] { fixture.requests() }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let (status, mime, data) = Self.fixture.take(request),
              let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                             headerFields: ["Content-Type": mime]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Private iCloud device renewal")
struct ICloudDeviceRenewalTests {
    private let now = Date(timeIntervalSince1970: 1_798_000_000)
    private let ticket = String(repeating: "a", count: 64)
    private let otherTicket = String(repeating: "b", count: 64)
    private let device = String(repeating: "1", count: 64)
    private let otherDevice = String(repeating: "2", count: 64)
    private let enrollChallenge = String(repeating: "c", count: 64)
    private let apiIdentifier = "fixture-public-api-identifier"

    private func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private func json(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func start(deviceID: String? = nil, expiresAt: Date? = nil, serverNow: Date? = nil) throws -> RenewalTransportFixture.Step {
        .init(.enrollStart, try json([
            "deviceId": deviceID ?? device, "challenge": enrollChallenge,
            "expiresAt": timestamp(expiresAt ?? (serverNow ?? now).addingTimeInterval(120)),
            "serverNow": timestamp(serverNow ?? now), "apiToken": apiIdentifier
        ]))
    }

    private func finish(renewedAt: Date? = nil) throws -> RenewalTransportFixture.Step {
        .init(.enrollFinish, try json(["deviceId": device, "renewedAt": timestamp(renewedAt ?? now)]))
    }

    private func challenge(_ value: String = "v1.fixture.challenge", expiresAt: Date? = nil,
                           serverNow: Date? = nil) throws -> RenewalTransportFixture.Step {
        .init(.challenge, try json(["challenge": value,
                                    "expiresAt": timestamp(expiresAt ?? (serverNow ?? now).addingTimeInterval(120)),
                                    "serverNow": timestamp(serverNow ?? now)]))
    }

    private func renewed(at date: Date? = nil) throws -> RenewalTransportFixture.Step {
        .init(.renew, try json(["renewedAt": timestamp(date ?? now)]))
    }

    private func stored(state: ICloudRenewalState = .enrolled) -> ICloudRenewalEnrollment {
        .init(deviceID: device, apiToken: apiIdentifier, ownerFingerprint: fixtureOwnerFingerprint, state: state, lastRenewedAt: now)
    }

    private func client(_ transport: any ICloudRenewalTransport, _ tokens: any ICloudRenewalTokenProvider,
                        _ identity: any ICloudRenewalSigningIdentity, _ store: any ICloudRenewalStateStore,
                        product: ICloudRenewalProduct = .anchor) -> ICloudDeviceRenewalClient {
        let fixed = now
        return .init(product: product, transport: transport, tokenProvider: tokens,
                     identity: identity, store: store, now: { fixed })
    }

    private func object(_ call: RenewalTransportFixture.Call) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: call.body) as? [String: Any])
    }

    private func base64URLDecode(_ value: String) throws -> Data {
        let padded = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return try #require(Data(base64Encoded: padded + String(repeating: "=", count: (4 - padded.count % 4) % 4)))
    }

    private func verifySignature(_ body: [String: Any], publicKey: P256.Signing.PublicKey,
                                 purpose: String, challenge: String, token: String) throws {
        let encoded = try #require(body["signature"] as? String)
        #expect(encoded.count == 86)
        #expect(!encoded.contains("="))
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: base64URLDecode(encoded))
        let message = ICloudRenewalWire.signedMessage(product: .anchor, purpose: purpose,
                                                      deviceID: device, challenge: challenge, webToken: token)
        #expect(publicKey.isValidSignature(signature, for: message))
    }

    @Test("Enrollment, fresh renewal and revoke use exact signed bodies and no persisted web token")
    func lifecycle() async throws {
        let transport = RenewalTransportFixture([
            try start(), try finish(), try challenge("renew.fixture"), try renewed(),
            try challenge("revoke.fixture"), .init(.revoke, "{\"revoked\":true}")
        ])
        let tokens = RenewalTokenFixture(["fixture-enroll-web-token", "fixture-renew-web-token"])
        let identity = RenewalIdentityFixture()
        let store = RenewalStoreFixture()
        let client = client(transport, tokens, identity, store)

        #expect(try await client.status() == .notEnrolled)
        await #expect(throws: ICloudRenewalError.confirmationRequired) {
            try await client.enroll(ticket: ticket, name: "Mac", confirmed: false)
        }
        await #expect(throws: ICloudRenewalError.invalidTicket) {
            try await client.enroll(ticket: "not-a-ticket", name: "Mac", confirmed: true)
        }
        #expect(await transport.calls.isEmpty)

        let enrolled = try await client.enroll(ticket: "  " + ticket.uppercased() + "\n", name: " Work Mac ", confirmed: true)
        #expect(enrolled.state == .enrolled)
        #expect(enrolled.deviceID == device)
        #expect(enrolled.lastRenewedAt == now)
        #expect(await store.writes.map(\.state) == [.pendingEnrollment, .enrolled])
        #expect(try await client.renewIfNeeded() == enrolled)
        #expect(await transport.calls.count == 2)
        #expect(try await client.renew().state == .enrolled)

        await #expect(throws: ICloudRenewalError.confirmationRequired) { try await client.revoke(confirmed: false) }
        #expect(try await client.revoke(confirmed: true) == .notEnrolled)
        #expect(await store.load() == nil)
        await #expect(throws: ICloudRenewalError.secureIdentityUnavailable) { try await identity.existingPublicKey() }
        #expect(await tokens.apiIdentifiers == [apiIdentifier, apiIdentifier])

        let calls = await transport.calls
        #expect(calls.map(\.endpoint) == [.enrollStart, .enrollFinish, .challenge, .renew, .challenge, .revoke])
        let startBody = try object(calls[0])
        #expect(Set(startBody.keys) == ["ticket", "publicKey", "name"])
        #expect(startBody["name"] as? String == "Work Mac")
        #expect(startBody["ticket"] as? String == ticket)
        let encodedKey = try #require(startBody["publicKey"] as? String)
        #expect(encodedKey.count == 87)
        let rawPublicKey = try base64URLDecode(encodedKey)
        #expect(rawPublicKey.count == 65 && rawPublicKey.first == 4)
        let publicKey = try P256.Signing.PublicKey(x963Representation: rawPublicKey)

        let enrollBody = try object(calls[1])
        #expect(Set(enrollBody.keys) == ["ticket", "deviceId", "challenge", "webToken", "signature"])
        try verifySignature(enrollBody, publicKey: publicKey, purpose: "enroll", challenge: enrollChallenge,
                            token: "fixture-enroll-web-token")
        let renewChallenge = try object(calls[2])
        #expect(Set(renewChallenge.keys) == ["deviceId", "purpose"])
        #expect(renewChallenge["purpose"] as? String == "renew")
        let renewBody = try object(calls[3])
        #expect(Set(renewBody.keys) == ["deviceId", "challenge", "webToken", "signature"])
        try verifySignature(renewBody, publicKey: publicKey, purpose: "renew", challenge: "renew.fixture",
                            token: "fixture-renew-web-token")
        let revokeBody = try object(calls[5])
        #expect(Set(revokeBody.keys) == ["deviceId", "challenge", "signature"])
        try verifySignature(revokeBody, publicKey: publicKey, purpose: "revoke", challenge: "revoke.fixture", token: "")

        let persisted = String(decoding: try JSONEncoder().encode(await store.writes), as: UTF8.self)
        #expect(!persisted.contains("fixture-enroll-web-token"))
        #expect(!persisted.contains("fixture-renew-web-token"))
        #expect(!persisted.contains(ticket))
        #expect(!persisted.contains(enrollChallenge))
        #expect(persisted.contains(apiIdentifier))
    }

    @Test("Lost finish acknowledgement is recoverable without a new signing identity")
    func interruptedEnrollment() async throws {
        let transport = RenewalTransportFixture([
            try start(), .init(.enrollFinish, error: .networkUnavailable),
            try challenge(), try renewed()
        ])
        let tokens = RenewalTokenFixture(["discarded-fixture-token", "fresh-recovery-token"])
        let identity = RenewalIdentityFixture()
        let store = RenewalStoreFixture()
        let client = client(transport, tokens, identity, store)
        await #expect(throws: ICloudRenewalError.networkUnavailable) {
            try await client.enroll(ticket: ticket, name: "Mac", confirmed: true)
        }
        #expect(try await client.status().state == .pendingEnrollment)
        let restored = try await client.renew()
        #expect(restored.state == .enrolled)
        #expect(restored.deviceID == device)
        #expect(await identity.preparations == 1)
        #expect(await tokens.apiIdentifiers.count == 2)
        let calls = await transport.calls
        #expect(try object(calls[3])["webToken"] as? String == "fresh-recovery-token")
    }

    @Test("Busy enrollment can retry the same ticket with a fresh credential and key")
    func busyEnrollment() async throws {
        let transport = RenewalTransportFixture([
            try start(), .init(.enrollFinish, error: .busy),
            try start(), try finish()
        ])
        let tokens = RenewalTokenFixture(["first-fixture-token", "second-fixture-token"])
        let identity = RenewalIdentityFixture()
        let store = RenewalStoreFixture()
        let client = client(transport, tokens, identity, store)
        await #expect(throws: ICloudRenewalError.busy) {
            try await client.enroll(ticket: ticket, name: "Mac", confirmed: true)
        }
        #expect(try await client.status().state == .pendingEnrollment)
        #expect(try await client.enroll(ticket: ticket, name: "Mac", confirmed: true).state == .enrolled)
        #expect(await identity.preparations == 1)
        let calls = await transport.calls
        #expect(try object(calls[0])["publicKey"] as? String == object(calls[2])["publicKey"] as? String)
        #expect(try object(calls[1])["webToken"] as? String != object(calls[3])["webToken"] as? String)
    }

    @Test("A different ticket cannot replace the ambiguous pending enrollment")
    func pendingCannotBeOverwritten() async throws {
        let transport = RenewalTransportFixture([
            try start(), .init(.enrollFinish, error: .networkUnavailable),
            try start(deviceID: otherDevice)
        ])
        let tokens = RenewalTokenFixture(["fixture-token"])
        let identity = RenewalIdentityFixture()
        let store = RenewalStoreFixture()
        let client = client(transport, tokens, identity, store)
        await #expect(throws: ICloudRenewalError.networkUnavailable) {
            try await client.enroll(ticket: ticket, name: "Mac", confirmed: true)
        }
        await #expect(throws: ICloudRenewalError.pendingEnrollment) {
            try await client.enroll(ticket: otherTicket, name: "Mac", confirmed: true)
        }
        #expect(try await client.status().deviceID == device)
        #expect(await tokens.apiIdentifiers.count == 1)
    }

    @Test("Revocation is locally durable before the network succeeds")
    func revokeRetry() async throws {
        let transport = RenewalTransportFixture([
            .init(.challenge, error: .networkUnavailable),
            .init(.challenge, error: .deviceNotAuthorized)
        ])
        let tokens = RenewalTokenFixture([])
        let identity = RenewalIdentityFixture(existing: true)
        let store = RenewalStoreFixture(stored())
        let client = client(transport, tokens, identity, store)
        await #expect(throws: ICloudRenewalError.networkUnavailable) { try await client.revoke(confirmed: true) }
        #expect(try await client.status().state == .revocationPending)
        #expect(try await client.renewIfNeeded(minimumInterval: 0).state == .revocationPending)
        await #expect(throws: ICloudRenewalError.revocationPending) { try await client.renew() }
        #expect(await transport.calls.count == 1)
        #expect(try await client.revoke(confirmed: true) == .notEnrolled)
        #expect(await store.load() == nil)
        #expect(await tokens.apiIdentifiers.isEmpty)
    }

    @Test("Only a challenge authorization failure proves that the recorded device no longer exists")
    func invalidDeviceScope() async throws {
        let transport = RenewalTransportFixture([
            try challenge(), .init(.renew, error: .deviceNotAuthorized),
            .init(.challenge, error: .deviceNotAuthorized)
        ])
        let identity = RenewalIdentityFixture(existing: true)
        let store = RenewalStoreFixture(stored())
        let client = client(transport, RenewalTokenFixture(["fixture-token"]), identity, store)
        await #expect(throws: ICloudRenewalError.deviceNotAuthorized) { try await client.renew() }
        #expect(try await client.status().state == .enrolled)
        await #expect(throws: ICloudRenewalError.deviceNotAuthorized) { try await client.renew() }
        #expect(try await client.status() == .notEnrolled)
        await #expect(throws: ICloudRenewalError.secureIdentityUnavailable) { try await identity.existingPublicKey() }
    }

    @Test("Pending enrollment signing identity survives a delayed finish and revocation disables renewal")
    func pendingMissingDeviceGrace() async throws {
        var pending = stored(state: .pendingEnrollment)
        pending.lastRenewedAt = nil
        pending.pendingExpiresAt = now.addingTimeInterval(100)
        let tokens = RenewalTokenFixture([])
        let transport = RenewalTransportFixture([
            .init(.challenge, error: .deviceNotAuthorized),
            .init(.challenge, error: .deviceNotAuthorized)
        ])
        let identity = RenewalIdentityFixture(existing: true)
        let store = RenewalStoreFixture(pending)
        let client = client(transport, tokens, identity, store)
        await #expect(throws: ICloudRenewalError.pendingEnrollment) { try await client.renew() }
        #expect(try await client.status().state == .pendingEnrollment)
        #expect(try await identity.existingPublicKey().count == 65)
        await #expect(throws: ICloudRenewalError.pendingEnrollment) { try await client.revoke(confirmed: true) }
        #expect(try await client.status().state == .revocationPending)
        #expect(try await client.renewIfNeeded(minimumInterval: 0).state == .revocationPending)
        #expect(await tokens.apiIdentifiers.isEmpty)

        pending.pendingExpiresAt = now.addingTimeInterval(-181)
        let expiredStore = RenewalStoreFixture(pending)
        let expiredIdentity = RenewalIdentityFixture(existing: true)
        let expiredClient = self.client(RenewalTransportFixture([.init(.challenge, error: .deviceNotAuthorized)]),
                                        tokens, expiredIdentity, expiredStore)
        await #expect(throws: ICloudRenewalError.deviceNotAuthorized) { try await expiredClient.renew() }
        #expect(try await expiredClient.status() == .notEnrolled)
        #expect(await expiredStore.load() == nil)
    }

    @Test("Concurrent operation and cancellation prevent a token from being sent after consent flow stops")
    func concurrentCancellation() async throws {
        let tokens = BlockingRenewalTokenFixture()
        let transport = RenewalTransportFixture([try start()])
        let store = RenewalStoreFixture()
        let client = client(transport, tokens, RenewalIdentityFixture(), store)
        let operation = Task { try await client.enroll(ticket: ticket, name: "Mac", confirmed: true) }
        var iterator = tokens.started.makeAsyncIterator()
        _ = await iterator.next()
        #expect(try await client.status().state == .pendingEnrollment)
        await #expect(throws: ICloudRenewalError.operationInProgress) { try await client.revoke(confirmed: true) }
        operation.cancel()
        await tokens.release()
        await #expect(throws: ICloudRenewalError.cancelled) { try await operation.value }
        #expect(await transport.calls.map(\.endpoint) == [.enrollStart])
        #expect(try await client.status().state == .pendingEnrollment)
    }

    @Test("A product can cancel its active renewal controller when the scene closes")
    @MainActor
    func controllerCancellation() async throws {
        let tokens = BlockingRenewalTokenFixture()
        let transport = RenewalTransportFixture([try start()])
        let client = client(transport, tokens, RenewalIdentityFixture(), RenewalStoreFixture())
        let controller = ICloudDeviceRenewalController(client: client)
        let operation = Task { @MainActor in
            await controller.enroll(ticket: ticket, name: "Phone", confirmed: true)
        }
        var iterator = tokens.started.makeAsyncIterator()
        _ = await iterator.next()
        #expect(controller.isBusy)
        #expect(await controller.renewIfNeeded() == false)
        #expect(controller.lastError == nil)
        controller.cancelCurrentOperation()
        await tokens.release()
        #expect(await operation.value == false)
        #expect(!controller.isBusy)
        #expect(controller.status.state == .pendingEnrollment)
        #expect(controller.lastError == .cancelled)
        #expect(await transport.calls.map(\.endpoint) == [.enrollStart])
    }

    @Test("Transport rejects redirect targets even on the same origin")
    func redirectsDenied() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let delegate = ICloudRenewalNoRedirect()
        #expect(delegate.responds(to: #selector(URLSessionTaskDelegate.urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:))))
        let source = try ICloudRenewalHTTPTransport.endpointURL(product: .anchor, endpoint: .renew)
        let task = session.dataTask(with: source)
        defer { task.cancel() }
        let response = try #require(HTTPURLResponse(url: source, statusCode: 307, httpVersion: nil, headerFields: nil))
        for target in [source, URL(string: "https://different.example/icloud/device/renew")!] {
            let denied = await withCheckedContinuation { continuation in
                delegate.urlSession(session, task: task, willPerformHTTPRedirection: response,
                                                     newRequest: URLRequest(url: target)) { forwarded in
                    continuation.resume(returning: forwarded == nil)
                }
            }
            #expect(denied)
        }
    }

    @Test("Clock skew does not discard a successful server enrollment or renewal receipt", arguments: [-3600.0, 60.0, 3600.0])
    func clockSkew(_ offset: TimeInterval) async throws {
        let server = now.addingTimeInterval(offset)
        let transport = RenewalTransportFixture([
            try start(serverNow: server), try finish(renewedAt: server),
            try challenge(serverNow: server), try renewed(at: server)
        ])
        let tokens = RenewalTokenFixture(["fixture-enrollment", "fixture-renewal"])
        let store = RenewalStoreFixture()
        let client = client(transport, tokens, RenewalIdentityFixture(), store)
        let enrolled = try await client.enroll(ticket: ticket, name: "Mac", confirmed: true)
        #expect(enrolled.state == .enrolled)
        #expect(enrolled.lastRenewedAt == now)
        let renewed = try await client.renew()
        #expect(renewed.state == .enrolled)
        #expect(renewed.lastRenewedAt == now)
        #expect(await store.load()?.state == .enrolled)
        #expect(try await client.renewIfNeeded(minimumInterval: 900) == renewed)
        #expect(await transport.calls.count == 4)
    }

    @Test("A fresh local receipt survives transient owner lookup failure without requesting a web token")
    func freshReceiptOffline() async throws {
        let tokens = RenewalTokenFixture([])
        let transport = RenewalTransportFixture([])
        let client = client(transport, tokens, RenewalIdentityFixture(existing: true), RenewalStoreFixture(stored()))
        await tokens.setLookupError(.networkUnavailable)
        #expect(try await client.renewIfNeeded(minimumInterval: 900).state == .enrolled)
        #expect(await transport.calls.isEmpty)
        #expect(await tokens.apiIdentifiers.isEmpty)
        await #expect(throws: ICloudRenewalError.networkUnavailable) { try await client.renewIfNeeded(minimumInterval: 0) }
        await tokens.setLookupError(.appleAccountUnavailable)
        await #expect(throws: ICloudRenewalError.appleAccountUnavailable) { try await client.renewIfNeeded(minimumInterval: 900) }
        await tokens.setLookupError(.cancelled)
        await #expect(throws: ICloudRenewalError.cancelled) { try await client.renewIfNeeded(minimumInterval: 900) }
        #expect(await transport.calls.isEmpty)
    }

    @Test("Expired or malformed challenges fail before fetching an Apple token")
    func invalidChallenge() async throws {
        let transport = RenewalTransportFixture([
            try challenge(expiresAt: now.addingTimeInterval(-1)),
            try challenge("invalid\nchallenge")
        ])
        let tokens = RenewalTokenFixture([])
        let client = client(transport, tokens, RenewalIdentityFixture(existing: true), RenewalStoreFixture(stored()))
        await #expect(throws: ICloudRenewalError.challengeExpired) { try await client.renew() }
        await #expect(throws: ICloudRenewalError.invalidResponse) { try await client.renew() }
        #expect(await tokens.apiIdentifiers.isEmpty)
    }

    @Test("A changed native Apple account cannot renew even during a not-yet-due foreground check")
    func ownerBinding() async throws {
        let tokens = RenewalTokenFixture([])
        let transport = RenewalTransportFixture([
            try challenge("revoke.fixture"), .init(.revoke, "{\"revoked\":true}")
        ])
        let identity = RenewalIdentityFixture(existing: true)
        let store = RenewalStoreFixture(stored())
        let client = client(transport, tokens, identity, store)
        await tokens.switchOwner(String(repeating: "e", count: 64))
        await #expect(throws: ICloudRenewalError.accountMismatch) {
            try await client.renewIfNeeded(minimumInterval: 900)
        }
        await #expect(throws: ICloudRenewalError.accountMismatch) { try await client.renew() }
        #expect(await transport.calls.isEmpty)
        #expect(await tokens.apiIdentifiers.isEmpty)
        #expect(try await client.status().state == .enrolled)
        // Device signing revocation remains available after the Apple switch.
        #expect(try await client.revoke(confirmed: true) == .notEnrolled)
        #expect(await transport.calls.map(\.endpoint) == [.challenge, .revoke])
        #expect(await tokens.apiIdentifiers.isEmpty)
    }

    @Test("A missing enrolled identity never generates a replacement or obtains an Apple token")
    func missingIdentity() async throws {
        let transport = RenewalTransportFixture([try challenge()])
        let tokens = RenewalTokenFixture([])
        let identity = RenewalIdentityFixture()
        let client = client(transport, tokens, identity, RenewalStoreFixture(stored()))
        await #expect(throws: ICloudRenewalError.secureIdentityUnavailable) { try await client.renew() }
        #expect(await identity.preparations == 0)
        #expect(await tokens.apiIdentifiers.isEmpty)
    }

    @Test("The actual HTTP transport bounds responses, requires JSON success and classifies edge outages")
    func httpTransport() async throws {
        let transport = ICloudRenewalHTTPTransport(product: .anchor, protocolClasses: [RenewalHTTPProtocol.self])
        let body = Data("{\"fixture\":true}".utf8)
        RenewalHTTPProtocol.prepare(status: 200, mime: "application/json", data: body)
        #expect(try await transport.post(.renew, body: body) == body)
        let request = try #require(RenewalHTTPProtocol.requests.last)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://anchor-icloud-mcp.sarthakagrawal927.workers.dev/icloud/device/renew")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)

        RenewalHTTPProtocol.prepare(status: 503, mime: "text/html", data: Data("fixture outage".utf8))
        await #expect(throws: ICloudRenewalError.serviceUnavailable) { try await transport.post(.renew, body: body) }
        RenewalHTTPProtocol.prepare(status: 429, mime: "text/plain", data: Data("fixture throttle".utf8))
        await #expect(throws: ICloudRenewalError.busy) { try await transport.post(.renew, body: body) }
        RenewalHTTPProtocol.prepare(status: 403, mime: "application/json",
                                    data: Data("{\"error\":{\"code\":\"invalid_device\"}}".utf8))
        await #expect(throws: ICloudRenewalError.deviceNotAuthorized) { try await transport.post(.challenge, body: body) }
        RenewalHTTPProtocol.prepare(status: 200, mime: "text/html", data: body)
        await #expect(throws: ICloudRenewalError.invalidResponse) { try await transport.post(.renew, body: body) }
        RenewalHTTPProtocol.prepare(status: 200, mime: "application/json", data: Data(repeating: 0x20, count: 32_769))
        await #expect(throws: ICloudRenewalError.invalidResponse) { try await transport.post(.renew, body: body) }
    }

    @Test("Canonical product origins, signature bytes and error codes are fixed")
    func wireContract() throws {
        let anchor = try ICloudRenewalHTTPTransport.endpointURL(product: .anchor, endpoint: .renew)
        let calorie = try ICloudRenewalHTTPTransport.endpointURL(product: .calorie, endpoint: .enrollStart)
        #expect(anchor.absoluteString == "https://anchor-icloud-mcp.sarthakagrawal927.workers.dev/icloud/device/renew")
        #expect(calorie.absoluteString == "https://calorie-icloud-mcp.sarthakagrawal927.workers.dev/icloud/device/enroll/start")
        #expect(anchor.query == nil && calorie.query == nil)
        #expect(ICloudRenewalProduct.anchor.containerIdentifier == "iCloud.com.significanthobbies.anchor")
        #expect(ICloudRenewalProduct.calorie.containerIdentifier == "iCloud.com.significanthobbies.calorie")
        let message = String(decoding: ICloudRenewalWire.signedMessage(product: .calorie, purpose: "revoke",
                                                                        deviceID: device, challenge: "fixture", webToken: ""), as: UTF8.self)
        #expect(message == "fleet-icloud-device-v1\ncalorie\nrevoke\n" + device + "\nfixture\ne3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        let rawError = Data("{\"error\":{\"code\":\"invalid_device\",\"message\":\"secret-fixture\"}}".utf8)
        #expect(ICloudRenewalHTTPTransport.serverError(rawError, status: 403) == .deviceNotAuthorized)
        #expect(ICloudRenewalHTTPTransport.serverError(rawError, status: 500) != .deviceNotAuthorized)
        #expect(!ICloudRenewalHTTPTransport.serverError(rawError, status: 403).localizedDescription.contains("secret-fixture"))
        let browserError = Data("{\"error\":{\"code\":\"browser_pairing_required\",\"message\":\"secret-fixture\"}}".utf8)
        #expect(ICloudRenewalHTTPTransport.serverError(browserError, status: 403) == .browserPairingRequired)
        #expect(ICloudRenewalHTTPTransport.serverError(browserError, status: 500) != .browserPairingRequired)
        #expect(ICloudRenewalHTTPTransport.serverError(browserError, status: 403).localizedDescription.contains("browser"))
        #expect(!ICloudRenewalHTTPTransport.serverError(browserError, status: 403).localizedDescription.contains("secret-fixture"))
        let expiryError = Data("{\"error\":{\"code\":\"execution_job_expired\"}}".utf8)
        #expect(ICloudRenewalHTTPTransport.serverError(expiryError, status: 410) == .executionJobExpired)
        #expect(ICloudRenewalHTTPTransport.serverError(expiryError, status: 500) != .executionJobExpired)
        let resultError = Data("{\"error\":{\"code\":\"execution_result_rejected\"}}".utf8)
        #expect(ICloudRenewalHTTPTransport.serverError(resultError, status: 422) == .executionResultRejected)
        #expect(ICloudRenewalHTTPTransport.serverError(resultError, status: 500) != .executionResultRejected)
        #expect(ICloudRenewalHTTPTransport.serverError(Data("unavailable".utf8), status: 503) == .serviceUnavailable)
        #expect(ICloudRenewalHTTPTransport.serverError(Data("throttled".utf8), status: 429) == .busy)
        #expect(ICloudRenewalCloudKitTokenProvider.ownerLookupError(NSError(domain: CKErrorDomain, code: CKError.Code.networkFailure.rawValue)) == .networkUnavailable)
        #expect(ICloudRenewalCloudKitTokenProvider.ownerLookupError(NSError(domain: CKErrorDomain, code: CKError.Code.notAuthenticated.rawValue)) == .appleAccountUnavailable)
        #expect(ICloudRenewalCloudKitTokenProvider.ownerLookupError(NSError(domain: CKErrorDomain, code: CKError.Code.operationCancelled.rawValue)) == .cancelled)
        #expect(ICloudRenewalCloudKitTokenProvider.ownerLookupError(CancellationError()) == .cancelled)
    }
}

private actor ExecutionReceiptFixture: ICloudExecutionReceiptStore {
    private var reservation: ICloudExecutionReservation?
    init(_ reservation: ICloudExecutionReservation? = nil) { self.reservation = reservation }
    func load() -> ICloudExecutionReservation? { reservation }
    func save(_ value: ICloudExecutionReservation) { reservation = value }
    func delete() { reservation = nil }
}

private struct OwnerChangingExecutionTransport: ICloudRenewalTransport {
    let base: RenewalTransportFixture
    let token: RenewalTokenFixture

    func post(_ endpoint: ICloudRenewalEndpoint, body: Data) async throws -> Data {
        let result = try await base.post(endpoint, body: body)
        if endpoint == .executionPoll { await token.switchOwner(String(repeating: "e", count: 64)) }
        return result
    }
}

@MainActor private final class ExecutionCallCounter {
    var count = 0
}

@Suite("Private iCloud device execution")
struct ICloudDeviceExecutionTests {
    private let device = String(repeating: "1", count: 64)
    private let job = String(repeating: "2", count: 64)
    private let claim = String(repeating: "3", count: 64)
    private let ticket = String(repeating: "4", count: 64)
    private let challenge = String(repeating: "5", count: 64)
    private let tool = "log_saved_food"
    private let serverNow = "2026-12-21T06:00:00.000Z"
    private let expires = "2026-12-21T06:04:00.000Z"

    private var enrolled: ICloudRenewalEnrollment {
        .init(deviceID: device, apiToken: "fixture-public-api", ownerFingerprint: fixtureOwnerFingerprint,
              state: .enrolled, lastRenewedAt: nil)
    }

    private var challengeStep: RenewalTransportFixture.Step {
        .init(.executionChallenge, """
            {"challenge":"\(challenge)","expiresAt":"\(expires)","serverNow":"\(serverNow)"}
            """)
    }

    private func pollStep(tool name: String? = nil, expiry: String? = nil) -> RenewalTransportFixture.Step {
        .init(.executionPoll, """
            {"serverNow":"\(serverNow)","job":{"jobId":"\(job)","claimId":"\(claim)","tool":"\(name ?? tool)","argsJSON":"{}","expiresAt":"\(expiry ?? expires)"}}
            """)
    }

    private var emptyPoll: RenewalTransportFixture.Step {
        .init(.executionPoll, "{\"serverNow\":\"\(serverNow)\",\"job\":null}")
    }

    private var accepted: RenewalTransportFixture.Step { .init(.executionComplete, "{\"accepted\":true}") }

    private func client(transport: any ICloudRenewalTransport, token: RenewalTokenFixture = .init([]),
                        identity: RenewalIdentityFixture = .init(existing: true), store: RenewalStoreFixture, receipts: ExecutionReceiptFixture)
        -> ICloudDeviceExecutionClient {
        .init(product: .calorie, transport: transport, tokenProvider: token, identity: identity, store: store, receipts: receipts)
    }

    private func body(_ call: RenewalTransportFixture.Call) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: call.body) as? [String: Any])
    }

    private func outcome(_ call: RenewalTransportFixture.Call) throws -> ICloudExecutionOutcome {
        let payload = try #require(try body(call)["payload"] as? String)
        let completion = try #require(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        #expect(completion["jobId"] as? String == job)
        #expect(completion["claimId"] as? String == claim)
        return try JSONDecoder().decode(ICloudExecutionOutcome.self, from: Data(try #require(completion["resultJSON"] as? String).utf8))
    }

    @Test("Enrollment is separately signed, confirmed and stores no Apple web token")
    func enrollment() async throws {
        let transport = RenewalTransportFixture([
            .init(.executionEnrollStart, """
                {"deviceId":"\(device)","challenge":"\(challenge)","expiresAt":"\(expires)","serverNow":"\(serverNow)","apiToken":"fixture-public-api"}
                """),
            .init(.executionEnrollFinish, "{\"deviceId\":\"\(device)\",\"renewedAt\":\"\(serverNow)\"}")
        ])
        let token = RenewalTokenFixture(["single-use-test-web-token"])
        let identity = RenewalIdentityFixture()
        let store = RenewalStoreFixture()
        let subject = client(transport: transport, token: token, identity: identity, store: store, receipts: .init())
        await #expect(throws: ICloudRenewalError.confirmationRequired) {
            _ = try await subject.enroll(ticket: ticket, name: "Test iPhone", confirmed: false)
        }
        #expect(await transport.calls.isEmpty)
        #expect(try await subject.enroll(ticket: ticket, name: "Test iPhone", confirmed: true).state == .enrolled)
        let calls = await transport.calls
        let finish = try body(try #require(calls.last))
        let encodedSignature = try #require(finish["signature"] as? String)
        let signatureData = try #require(Data(base64Encoded: encodedSignature.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "=="))
        let publicKey = try P256.Signing.PublicKey(x963Representation: await identity.existingPublicKey())
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: signatureData)
        let signed = ICloudExecutionWire.signedMessage(product: .calorie, purpose: "enroll", deviceID: device, challenge: challenge,
                                                      payload: "single-use-test-web-token")
        #expect(publicKey.isValidSignature(signature, for: signed))
        #expect(!publicKey.isValidSignature(signature, for: ICloudRenewalWire.signedMessage(product: .calorie, purpose: "enroll",
                                                                                           deviceID: device, challenge: challenge,
                                                                                           webToken: "single-use-test-web-token")))
        let stored = try JSONEncoder().encode(try #require(await store.load()))
        #expect(!String(decoding: stored, as: UTF8.self).contains("single-use-test-web-token"))
    }

    @Test("A lost completion acknowledgement retries the exact receipt without running product code again")
    @MainActor func retryReceipt() async throws {
        let receipts = ExecutionReceiptFixture()
        let transport = RenewalTransportFixture([challengeStep, pollStep(), challengeStep,
                                                 .init(.executionComplete, error: .networkUnavailable),
                                                 challengeStep, accepted, challengeStep, emptyPoll])
        let subject = client(transport: transport, store: .init(enrolled), receipts: receipts)
        let counter = ExecutionCallCounter()
        let execute: @MainActor @Sendable (ICloudExecutionJob) async -> ICloudExecutionOutcome = { request in
            counter.count += 1
            #expect(request.jobId == job)
            #expect(request.verifiedOwnerFingerprint == fixtureOwnerFingerprint)
            #expect(request.expiresAt > Date())
            #expect(request.expiresAt.timeIntervalSinceNow <= 241)
            if let encoded = try? JSONEncoder().encode(request) {
                #expect(!String(decoding: encoded, as: UTF8.self).contains(fixtureOwnerFingerprint))
            }
            #expect(await receipts.load()?.jobId == job)
            #expect(await receipts.load()?.outcome == nil)
            return .init(state: .applied, resultJSON: "{\"committed\":true}")
        }
        await #expect(throws: ICloudRenewalError.networkUnavailable) { _ = try await subject.poll(capabilities: [tool], execute: execute) }
        #expect(await receipts.load()?.outcome?.state == .applied)
        #expect(try await subject.poll(capabilities: [tool], execute: execute).isEnrolled)
        #expect(counter.count == 1)
        #expect(await receipts.load() == nil)
        let completions = await transport.calls.filter { $0.endpoint == .executionComplete }
        #expect(completions.count == 2)
        #expect(try body(completions[0])["payload"] as? String == body(completions[1])["payload"] as? String)
        #expect(try outcome(completions[1]).state == .applied)
    }

    @Test("A recovered reservation returns indeterminate without re-executing")
    func interruptedReservation() async throws {
        let receipts = ExecutionReceiptFixture(.init(deviceID: device, jobId: job, claimId: claim))
        let transport = RenewalTransportFixture([challengeStep, accepted, challengeStep, emptyPoll])
        let subject = client(transport: transport, store: .init(enrolled), receipts: receipts)
        _ = try await subject.poll(capabilities: [tool]) { _ in
            Issue.record("Interrupted native operation must not run again")
            return .init(state: .rejected, errorCode: "unexpected")
        }
        let completion = try #require(await transport.calls.first { $0.endpoint == .executionComplete })
        #expect(try outcome(completion) == .init(state: .indeterminate, errorCode: "interrupted_execution"))
        #expect(await receipts.load() == nil)
    }

    @Test("An exact expired receipt is discarded after server confirmation")
    func expiredReceipt() async throws {
        let receipts = ExecutionReceiptFixture(.init(deviceID: device, jobId: job, claimId: claim,
                                                       outcome: .init(state: .applied, resultJSON: "{}")))
        let transport = RenewalTransportFixture([challengeStep, .init(.executionComplete, error: .executionJobExpired), challengeStep, emptyPoll])
        let subject = client(transport: transport, store: .init(enrolled), receipts: receipts)
        _ = try await subject.poll(capabilities: [tool]) { _ in .init(state: .rejected, errorCode: "unexpected") }
        #expect(await receipts.load() == nil)
    }

    @Test("Owner mismatch blocks requests and a switched owner cannot receive a prior outcome")
    func ownerBinding() async throws {
        let token = RenewalTokenFixture([])
        let receipts = ExecutionReceiptFixture()
        let transport = RenewalTransportFixture([challengeStep, pollStep(), challengeStep, accepted, challengeStep, emptyPoll])
        let subject = client(transport: transport, token: token, store: .init(enrolled), receipts: receipts)
        await token.switchOwner(String(repeating: "e", count: 64))
        await #expect(throws: ICloudRenewalError.accountMismatch) {
            _ = try await subject.poll(capabilities: [tool]) { _ in .init(state: .applied, resultJSON: "{}") }
        }
        #expect(await transport.calls.isEmpty)
        await token.switchOwner(fixtureOwnerFingerprint)
        await #expect(throws: ICloudRenewalError.accountMismatch) {
            _ = try await subject.poll(capabilities: [tool]) { _ in
                await token.switchOwner(String(repeating: "e", count: 64))
                return .init(state: .applied, resultJSON: "{\"committed\":true}")
            }
        }
        #expect(await transport.calls.filter { $0.endpoint == .executionComplete }.isEmpty)
        #expect(await receipts.load()?.outcome?.state == .applied)
        await token.switchOwner(fixtureOwnerFingerprint)
        _ = try await subject.poll(capabilities: [tool]) { _ in .init(state: .rejected, errorCode: "unexpected") }
        #expect(await receipts.load() == nil)
    }

    @Test("Unsupported or expired requests are rejected before native execution", arguments: ["unsupported", "expired"])
    func rejectedBeforeExecution(_ reason: String) async throws {
        let requestedTool = reason == "unsupported" ? "create_journal_record" : tool
        let transport = RenewalTransportFixture([challengeStep, pollStep(tool: requestedTool, expiry: reason == "expired" ? serverNow : expires),
                                                 challengeStep, accepted])
        let subject = client(transport: transport, store: .init(enrolled), receipts: .init())
        _ = try await subject.poll(capabilities: [tool]) { _ in
            Issue.record("Unsupported or expired request reached product code")
            return .init(state: .rejected, errorCode: "unexpected")
        }
        let completion = try #require(await transport.calls.last)
        #expect(try outcome(completion) == .init(state: .rejected, errorCode: reason == "expired" ? "job_expired" : "unsupported_tool"))
    }

    @Test("Revocation disables execution durably before network acknowledgement")
    func revocation() async throws {
        let store = RenewalStoreFixture(enrolled)
        let receipts = ExecutionReceiptFixture()
        let transport = RenewalTransportFixture([challengeStep, .init(.executionRevoke, error: .networkUnavailable),
                                                 challengeStep, .init(.executionRevoke, "{\"revoked\":true}")])
        let subject = client(transport: transport, store: store, receipts: receipts)
        await #expect(throws: ICloudRenewalError.networkUnavailable) { _ = try await subject.revoke(confirmed: true) }
        #expect(await store.load()?.state == .revocationPending)
        #expect(try await subject.poll(capabilities: [tool]) { _ in .init(state: .rejected, errorCode: "unexpected") }.state == .revocationPending)
        #expect(await transport.calls.count == 2)
        #expect(try await subject.revoke(confirmed: true).state == .notEnrolled)
        #expect(await store.load() == nil)
    }

    @Test("Unknown device authorization stops further claims and retains the local key until revocation")
    func revokedDevice() async throws {
        let store = RenewalStoreFixture(enrolled)
        let identity = RenewalIdentityFixture(existing: true)
        let transport = RenewalTransportFixture([.init(.executionChallenge, error: .deviceNotAuthorized)])
        let subject = client(transport: transport, identity: identity, store: store, receipts: .init())
        await #expect(throws: ICloudRenewalError.deviceNotAuthorized) {
            _ = try await subject.poll(capabilities: [tool]) { _ in .init(state: .applied, resultJSON: "{}") }
        }
        #expect(await store.load()?.state == .revocationPending)
        #expect(try await identity.existingPublicKey().count == 65)
        _ = try await subject.poll(capabilities: [tool]) { _ in .init(state: .applied, resultJSON: "{}") }
        #expect(await transport.calls.count == 1)
    }

    @Test("A signed poll recovers lost enrollment acknowledgement without fetching another Apple token")
    func recoverEnrollment() async throws {
        var pending = enrolled
        pending.state = .pendingEnrollment
        pending.pendingExpiresAt = Date().addingTimeInterval(60)
        let token = RenewalTokenFixture([])
        let transport = RenewalTransportFixture([challengeStep, emptyPoll])
        let subject = client(transport: transport, token: token, store: .init(pending), receipts: .init())
        #expect(try await subject.poll(capabilities: [tool]) { _ in .init(state: .rejected, errorCode: "unexpected") }.state == .enrolled)
        #expect(await token.apiIdentifiers.isEmpty)
        #expect(await transport.calls.map(\.endpoint) == [.executionChallenge, .executionPoll])
    }

    @Test("A deeply escaped result stays within the outer request bound")
    func encodedResultBound() async throws {
        let transport = RenewalTransportFixture([challengeStep, pollStep(), challengeStep, accepted])
        let subject = client(transport: transport, store: .init(enrolled), receipts: .init())
        // Raw result is under 12 KB, but multiple JSON string envelopes make
        // the signed completion request too large to upload as-is.
        let value = String(repeating: "\\", count: 5_900)
        let result = String(decoding: try JSONEncoder().encode(["value": value]), as: UTF8.self)
        #expect(result.utf8.count < ICloudExecutionWire.maxObjectBytes)
        _ = try await subject.poll(capabilities: [tool]) { _ in .init(state: .applied, resultJSON: result) }
        let call = try #require(await transport.calls.last)
        #expect(call.body.count <= 32_768)
        #expect(try outcome(call) == .init(state: .indeterminate, errorCode: "result_too_large"))
    }

    @Test("A definitive rejected product receipt is replaced once without repeating the native operation", arguments: [false, true])
    @MainActor func rejectedReceipt(secondRejection: Bool) async throws {
        let receipts = ExecutionReceiptFixture()
        let rejected = RenewalTransportFixture.Step(.executionComplete, error: .executionResultRejected)
        let transport = RenewalTransportFixture([challengeStep, pollStep(), challengeStep, rejected,
                                                 challengeStep, secondRejection ? rejected : accepted, challengeStep, emptyPoll])
        let subject = client(transport: transport, store: .init(enrolled), receipts: receipts)
        let counter = ExecutionCallCounter()
        let execute: @MainActor @Sendable (ICloudExecutionJob) async -> ICloudExecutionOutcome = { _ in
            counter.count += 1
            return .init(state: .applied, resultJSON: "{}")
        }
        if secondRejection {
            await #expect(throws: ICloudRenewalError.executionResultRejected) { _ = try await subject.poll(capabilities: [tool], execute: execute) }
        } else { _ = try await subject.poll(capabilities: [tool], execute: execute) }
        #expect(await receipts.load() == nil)
        _ = try await subject.poll(capabilities: [tool], execute: execute)
        #expect(counter.count == 1)
        let completions = await transport.calls.filter { $0.endpoint == .executionComplete }
        #expect(completions.count == 2)
        #expect(try outcome(completions[0]).state == .applied)
        #expect(try outcome(completions[1]) == .init(state: .indeterminate, errorCode: "result_rejected"))
    }

    @Test("An owner switch before calling product code records a definite rejection")
    func beforeExecutionOwnerChange() async throws {
        let token = RenewalTokenFixture([])
        let receipts = ExecutionReceiptFixture()
        let transport = RenewalTransportFixture([challengeStep, pollStep()])
        let subject = client(transport: OwnerChangingExecutionTransport(base: transport, token: token),
                             token: token, store: .init(enrolled), receipts: receipts)
        await #expect(throws: ICloudRenewalError.accountMismatch) {
            _ = try await subject.poll(capabilities: [tool]) { _ in
                Issue.record("Changed owner reached native execution")
                return .init(state: .applied, resultJSON: "{}")
            }
        }
        #expect(await receipts.load()?.outcome == .init(state: .rejected, errorCode: "account_mismatch"))
        #expect(await transport.calls.count == 2)
    }

    @Test("Revoking delivers a pending exact result before removing the remote device")
    func revokePendingReceipt() async throws {
        let receipts = ExecutionReceiptFixture(.init(deviceID: device, jobId: job, claimId: claim,
                                                       outcome: .init(state: .applied, resultJSON: "{}")))
        let transport = RenewalTransportFixture([challengeStep, accepted, challengeStep, .init(.executionRevoke, "{\"revoked\":true}")])
        let subject = client(transport: transport, store: .init(enrolled), receipts: receipts)
        #expect(try await subject.revoke(confirmed: true).state == .notEnrolled)
        #expect(await transport.calls.map(\.endpoint) == [.executionChallenge, .executionComplete, .executionChallenge, .executionRevoke])
        #expect(await receipts.load() == nil)
    }

    @Test("Independent app processes share an exclusive per-product receipt lock")
    func processLock() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstLock = ICloudExecutionProcessLock(directory: directory)
        let secondLock = ICloudExecutionProcessLock(directory: directory)
        let first = try firstLock.acquire(product: .calorie)
        defer { ICloudExecutionProcessLock.release(first) }
        #expect(throws: ICloudRenewalError.operationInProgress) { _ = try secondLock.acquire(product: .calorie) }
        let otherProduct = try secondLock.acquire(product: .anchor)
        ICloudExecutionProcessLock.release(otherProduct)
        let otherProductAgain = try firstLock.acquire(product: .anchor)
        ICloudExecutionProcessLock.release(otherProductAgain)
    }
}
#endif
