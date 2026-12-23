#if os(iOS) || os(macOS) || os(watchOS)
import Foundation

/// No cookies, caches, credential forwarding, or redirects. The only
/// permitted destination is the explicitly configured product companion.
final class HostedJournalHTTPTransport: HostedJournalTransport {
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
        configuration.timeoutIntervalForRequest = 45
        configuration.timeoutIntervalForResource = 90
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        session = URLSession(configuration: configuration, delegate: ICloudRenewalNoRedirect(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    static func endpointURL(product: ICloudRenewalProduct, endpoint: HostedJournalEndpoint) throws -> URL {
        guard var components = URLComponents(url: product.companionOrigin, resolvingAgainstBaseURL: false),
              components.scheme == "https", components.host != nil, components.port == nil,
              components.user == nil, components.password == nil, components.query == nil,
              components.fragment == nil, components.path.isEmpty else { throw HostedJournalError.invalidResponse }
        components.path = endpoint.rawValue
        guard let result = components.url, result.absoluteString == product.companionOrigin.absoluteString + endpoint.rawValue else {
            throw HostedJournalError.invalidResponse
        }
        return result
    }

    func post(_ endpoint: HostedJournalEndpoint, body: Data) async throws -> Data {
        guard body.count <= HostedJournalWire.maxEnvelope else { throw HostedJournalError.invalidPayload }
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
                  !(300...399).contains(http.statusCode) else { throw HostedJournalError.invalidResponse }
            let successful = (200...299).contains(http.statusCode)
            guard http.mimeType?.lowercased() == "application/json" else {
                throw successful ? HostedJournalError.invalidResponse : Self.serverError(Data(), status: http.statusCode)
            }
            guard http.expectedContentLength <= HostedJournalWire.maxEnvelope else { throw HostedJournalError.invalidResponse }
            var data = Data()
            if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
            for try await byte in bytes {
                guard data.count < HostedJournalWire.maxEnvelope else { throw HostedJournalError.invalidResponse }
                data.append(byte)
            }
            guard successful else { throw Self.serverError(data, status: http.statusCode) }
            return data
        } catch let error as HostedJournalError { throw error }
        catch is CancellationError { throw HostedJournalError.cancelled }
        catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw HostedJournalError.cancelled }
            throw HostedJournalError.networkUnavailable
        }
    }

    /// Keep only recognized-shaped error codes, never provider text, request
    /// payloads, server credentials, or URLs in an error exposed to the app.
    static func serverError(_ data: Data, status: Int) -> HostedJournalError {
        struct Failure: Decodable { let code: String?; let error: Nested? }
        struct Nested: Decodable { let code: String }
        let safeCodes: Set<String> = ["invalid_input", "invalid_device", "invalid_enrollment", "account_mismatch",
            "consent_changed", "unauthorized", "insufficient_scope", "conflict", "migration_conflict", "invalid_manifest",
            "busy", "indeterminate", "unavailable", "upstream_error", "reconnect_required", "authority_changed",
            "not_found", "unsupported", "rate_limited", "device_limit", "expired", "invalid_record",
            "too_many_records", "execution_unconfirmed", "protected_record", "reference_missing"]
        guard let response = try? JSONDecoder().decode(Failure.self, from: data),
              let code = response.error?.code ?? response.code, safeCodes.contains(code) else {
            return status >= 500 ? .serviceUnavailable : .invalidResponse
        }
        return .server(code: code, status: status)
    }
}
#endif
