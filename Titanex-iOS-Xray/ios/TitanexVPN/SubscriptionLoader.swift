import Foundation
import CryptoKit

struct ServerLocation: Identifiable {
    let id: String
    let title: String
    let protocolName: String
    let link: String
}

private final class HTTPSRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard request.url?.scheme?.lowercased() == "https", request.url?.host != nil,
              request.url?.user == nil, request.url?.password == nil else {
            completionHandler(nil)
            return
        }
        var sanitized = request
        sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
        completionHandler(sanitized)
    }
}

@MainActor
final class SubscriptionLoader {
    private let delegate = HTTPSRedirect()
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }()

    func load(_ url: URL) async throws -> [ServerLocation] {
        guard url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil else { throw APIError.invalidSubscription }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("TitanexVPN-iOS/0.1", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              data.count <= 1_000_000, let text = String(data: data, encoding: .utf8) else {
            throw APIError.invalidSubscription
        }
        return Self.parse(text)
    }

    private static func parse(_ raw: String) -> [ServerLocation] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let text: String
        if trimmed.contains("://") { text = trimmed }
        else {
            var base64 = trimmed.replacingOccurrences(of: "\\s", with: "", options: .regularExpression)
                .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
            text = Data(base64Encoded: base64).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        }
        let supported = Set(["vless", "vmess"])
        return text.components(separatedBy: .newlines).enumerated().compactMap { index, line in
            let link = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let scheme = link.components(separatedBy: "://").first?.lowercased(),
                  supported.contains(scheme), link.contains("://") else { return nil }
            var title = "Сервер \(index + 1)"
            if let fragment = link.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).dropFirst().first {
                let decoded = String(fragment).removingPercentEncoding ?? String(fragment)
                if !decoded.isEmpty { title = String(decoded.prefix(100)) }
            }
            let id = SHA256.hash(data: Data(link.utf8)).map { String(format: "%02x", $0) }.joined()
            return ServerLocation(id: id, title: title, protocolName: scheme.uppercased(), link: link)
        }
    }
}
