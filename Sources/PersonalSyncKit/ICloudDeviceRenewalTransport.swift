#if os(iOS) || os(macOS) || os(watchOS)
import CloudKit
import CryptoKit
import Foundation

/// A redirect must never resend an Apple web token or enrollment ticket to a
/// different URL. Even same-origin redirects are outside the wire contract.
final class ICloudRenewalNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class ICloudRenewalHTTPTransport: ICloudRenewalTransport {
    private let product: ICloudRenewalProduct
    private let session: URLSession

    init(product: ICloudRenewalProduct, protocolClasses: [AnyClass]? = nil) {
        self.product = product
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 45
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        session = URLSession(configuration: configuration, delegate: ICloudRenewalNoRedirect(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    static func endpointURL(product: ICloudRenewalProduct, endpoint: ICloudRenewalEndpoint) throws -> URL {
        guard var components = URLComponents(url: product.companionOrigin, resolvingAgainstBaseURL: false),
              components.scheme == "https", components.host != nil, components.port == nil,
              components.user == nil, components.password == nil, components.query == nil,
              components.fragment == nil, components.path.isEmpty else { throw ICloudRenewalError.invalidResponse }
        components.path = endpoint.rawValue
        guard let url = components.url, url.absoluteString == product.companionOrigin.absoluteString + endpoint.rawValue else {
            throw ICloudRenewalError.invalidResponse
        }
        return url
    }

    func post(_ endpoint: ICloudRenewalEndpoint, body: Data) async throws -> Data {
        let url = try Self.endpointURL(product: product, endpoint: endpoint)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.httpBody = body

        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.url == url,
                  !(300...399).contains(http.statusCode) else { throw ICloudRenewalError.invalidResponse }
            let successful = (200...299).contains(http.statusCode)
            guard http.mimeType?.lowercased() == "application/json" else {
                throw successful ? ICloudRenewalError.invalidResponse : Self.serverError(Data(), status: http.statusCode)
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 32_768 else { throw ICloudRenewalError.invalidResponse }
                data.append(byte)
            }
            guard successful else {
                throw Self.serverError(data, status: http.statusCode)
            }
            return data
        } catch let error as ICloudRenewalError { throw error }
        catch is CancellationError { throw ICloudRenewalError.cancelled }
        catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw ICloudRenewalError.cancelled }
            throw ICloudRenewalError.networkUnavailable
        }
    }

    static func serverError(_ data: Data, status: Int) -> ICloudRenewalError {
        struct Envelope: Decodable {
            struct Failure: Decodable { let code: String }
            let error: Failure
        }
        guard let code = try? JSONDecoder().decode(Envelope.self, from: data).error.code else {
            if status == 429 { return .busy }
            return status >= 500 || status == 404 ? .serviceUnavailable : .invalidResponse
        }
        // Never propagate a raw server message, request body, or underlying
        // URLSession error that could contain credentials.
        return switch code {
        case "invalid_enrollment": .enrollmentExpired
        case "invalid_device" where status == 403: .deviceNotAuthorized
        case "account_mismatch": .accountMismatch
        case "busy" where status == 409: .busy
        case "reconnect_required": .appleAuthorizationRequired
        case "browser_pairing_required" where status == 403: .browserPairingRequired
        case "execution_job_expired" where status == 410: .executionJobExpired
        case "execution_result_rejected" where status == 422: .executionResultRejected
        case "device_limit": .deviceLimit
        case "invalid_input": .invalidResponse
        case "upstream_error", "unavailable": .serviceUnavailable
        default: .serviceUnavailable
        }
    }
}

struct ICloudRenewalCloudKitTokenProvider: ICloudRenewalTokenProvider {
    private let product: ICloudRenewalProduct

    init(product: ICloudRenewalProduct) { self.product = product }

    func currentOwnerFingerprint() async throws -> String {
        let container = CKContainer(identifier: product.containerIdentifier)
        return Self.fingerprint(try await owner(in: container))
    }

    func fetchWebToken(apiToken: String, expectedOwnerFingerprint: String) async throws -> String {
        guard ICloudRenewalWire.validAPIIdentifier(apiToken), ICloudRenewalWire.isHexID(expectedOwnerFingerprint) else {
            throw ICloudRenewalError.invalidResponse
        }
        let container = CKContainer(identifier: product.containerIdentifier)
        let initialOwner = try await owner(in: container)
        guard Self.fingerprint(initialOwner) == expectedOwnerFingerprint else { throw ICloudRenewalError.accountMismatch }

        try Task.checkCancellation()
        let operation = CKFetchWebAuthTokenOperation(apiToken: apiToken)
        operation.qualityOfService = .userInitiated
        let request = ICloudRenewalTokenRequest(operation: operation)
        operation.fetchWebAuthTokenResultBlock = { [weak request] result in
            switch result {
            case let .success(token): request?.finish(.success(token))
            case .failure: request?.finish(.failure(.appleAuthorizationRequired))
            }
        }
        let token: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if request.install(continuation) {
                    container.privateCloudDatabase.add(operation)
                }
            }
        } onCancel: {
            request.cancel()
        }
        try Task.checkCancellation()
        guard try await owner(in: container) == initialOwner else { throw ICloudRenewalError.accountMismatch }
        try Task.checkCancellation()
        return token
    }

    private func owner(in container: CKContainer) async throws -> CKRecord.ID {
        do {
            switch try await container.accountStatus() {
            case .available: break
            case .noAccount, .restricted: throw ICloudRenewalError.appleAccountUnavailable
            case .couldNotDetermine, .temporarilyUnavailable: throw ICloudRenewalError.serviceUnavailable
            @unknown default: throw ICloudRenewalError.serviceUnavailable
            }
            return try await container.userRecordID()
        } catch let error as ICloudRenewalError { throw error }
        catch { throw Self.ownerLookupError(error, taskCancelled: Task.isCancelled) }
    }

    static func ownerLookupError(_ error: Error, taskCancelled: Bool = false) -> ICloudRenewalError {
        if taskCancelled || error is CancellationError { return .cancelled }
        guard let code = (error as? CKError)?.code else { return .serviceUnavailable }
        switch code {
        case .operationCancelled: return .cancelled
        case .notAuthenticated: return .appleAccountUnavailable
        case .networkUnavailable, .networkFailure: return .networkUnavailable
        case .requestRateLimited, .zoneBusy: return .busy
        default: return .serviceUnavailable
        }
    }

    private static func fingerprint(_ owner: CKRecord.ID) -> String {
        SHA256.hash(data: Data(owner.recordName.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// A cancelled CloudKit operation may finish after its task has returned.
/// Resume the continuation exactly once even if cancellation wins before
/// the operation is added to the private database.
private final class ICloudRenewalTokenRequest: @unchecked Sendable {
    private let lock = NSLock()
    private let operation: CKFetchWebAuthTokenOperation
    private var continuation: CheckedContinuation<String, any Error>?
    private var completion: Result<String, ICloudRenewalError>?
    private var finished = false

    init(operation: CKFetchWebAuthTokenOperation) { self.operation = operation }

    func install(_ continuation: CheckedContinuation<String, any Error>) -> Bool {
        lock.lock()
        if finished {
            let result = completion ?? .failure(.cancelled)
            completion = nil
            lock.unlock()
            continuation.resume(with: result.mapError { $0 as any Error })
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func finish(_ result: Result<String, ICloudRenewalError>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        if continuation == nil { completion = result }
        lock.unlock()
        continuation?.resume(with: result.mapError { $0 as any Error })
    }

    func cancel() {
        finish(.failure(.cancelled))
        operation.cancel()
    }
}
#endif
