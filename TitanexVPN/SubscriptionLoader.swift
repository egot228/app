import Foundation
import CryptoKit
import UIKit

struct ServerLocation: Identifiable {
    let id: String
    let title: String
    let protocolName: String
    let link: String
}

struct LoadedSubscription {
    let servers: [ServerLocation]
    let used: Int64?
    let total: Int64?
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
        if response.url?.host?.lowercased() != request.url?.host?.lowercased() {
            ["x-hwid", "x-device-os", "x-ver-os", "x-device-model"].forEach { sanitized.setValue(nil, forHTTPHeaderField: $0) }
        }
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

    func load(_ url: URL) async throws -> LoadedSubscription {
        guard url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil else { throw APIError.invalidSubscription }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let key = "titanex.subscription.hwid"
        let hwid = UserDefaults.standard.string(forKey: key) ?? UUID().uuidString
        UserDefaults.standard.set(hwid, forKey: key)
        request.setValue("TitanexVPN-iOS/3.4.3", forHTTPHeaderField: "User-Agent")
        request.setValue(hwid, forHTTPHeaderField: "x-hwid")
        request.setValue("iOS", forHTTPHeaderField: "x-device-os")
        request.setValue(UIDevice.current.systemVersion, forHTTPHeaderField: "x-ver-os")
        request.setValue(UIDevice.current.model, forHTTPHeaderField: "x-device-model")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              data.count <= 1_000_000, let text = String(data: data, encoding: .utf8) else {
            throw APIError.invalidSubscription
        }
        if http.value(forHTTPHeaderField: "x-hwid-not-supported")?.lowercased() == "true" ||
            http.value(forHTTPHeaderField: "x-hwid-max-devices-reached")?.lowercased() == "true" ||
            http.value(forHTTPHeaderField: "x-hwid-limit")?.lowercased() == "true" {
            throw APIError.invalidSubscription
        }
        let fields = (http.value(forHTTPHeaderField: "subscription-userinfo") ?? "")
            .split(whereSeparator: { $0 == ";" || $0 == "," }).reduce(into: [String: Int64]()) { values, item in
                let pair = item.split(separator: "=", maxSplits: 1)
                if pair.count == 2, let value = Int64(pair[1].trimmingCharacters(in: .whitespaces)), value >= 0 {
                    values[pair[0].trimmingCharacters(in: .whitespaces).lowercased()] = value
                }
            }
        let upload = fields["upload"], download = fields["download"]
        let sum = (upload ?? 0).addingReportingOverflow(download ?? 0)
        let used: Int64? = (upload != nil || download != nil) && !sum.overflow ? sum.partialValue : nil
        return LoadedSubscription(servers: Self.parse(text), used: used, total: fields["total"])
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
