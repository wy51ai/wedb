import Foundation

/// Lightweight `URLSession` wrapper that honors `SSLMode` (including self-signed certs for `.require`/`.prefer`).
final class HTTPTransport: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let verifyCertificates: Bool
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = max(timeout, 600)
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg, delegate: verifyCertificates ? nil : self, delegateQueue: nil)
    }()
    private let timeout: TimeInterval

    init(sslMode: SSLMode, timeoutSeconds: Int) {
        self.verifyCertificates = (sslMode == .verifyFull)
        self.timeout = TimeInterval(max(2, timeoutSeconds))
        super.init()
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DatabaseError(L("Unexpected response from server"))
        }
        return (data, http)
    }

    func invalidate() {
        session.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if !verifyCertificates,
           challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            return (.useCredential, URLCredential(trust: trust))
        }
        return (.performDefaultHandling, nil)
    }

    static func jsonCell(_ value: Any) -> String? {
        if value is NSNull { return nil }
        if let s = value as? String { return s }
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return n.boolValue ? "true" : "false"
            }
            return n.stringValue
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return String(describing: value)
    }
}
