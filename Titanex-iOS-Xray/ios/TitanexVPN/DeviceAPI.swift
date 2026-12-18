import Foundation
import Security
import UIKit

struct DeviceRegistration: Decodable {
    let deviceID: String
    let accessToken: String
    enum CodingKeys: String, CodingKey { case deviceID = "device_id", accessToken = "access_token" }
}

private struct DeviceInfo: Decodable {
    let id: String?
    let deviceID: String?
    enum CodingKeys: String, CodingKey { case id, deviceID = "device_id" }
}

struct AssignmentResponse: Decodable {
    struct Subscription: Decodable {
        let source: String
        let url: URL
        let expiresAt: String
        enum CodingKeys: String, CodingKey { case source, url, expiresAt = "expires_at" }
    }
    let status: String
    let subscription: Subscription?
}

struct Catalog: Decodable {
    struct Plan: Decodable, Identifiable {
        let id: String
        let title: String
        let priceMinor: Int
        let currency: String
        let description: String?
        let durationDays: Int?
        enum CodingKeys: String, CodingKey {
            case id, title, currency, description
            case priceMinor = "price_minor", durationDays = "duration_days"
        }
    }
    let plans: [Plan]
}

enum APIError: LocalizedError {
    case unauthorized, invalidResponse, invalidSubscription, server(Int), storage
    var errorDescription: String? {
        switch self {
        case .unauthorized: return "Доступ устройства отозван. Обратитесь в поддержку."
        case .invalidResponse: return "Сервер вернул некорректный ответ."
        case .invalidSubscription: return "Не удалось проверить данные подписки."
        case .server(let code): return "Ошибка сервера (HTTP \(code))."
        case .storage: return "Не удалось сохранить данные устройства."
        }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private enum CredentialStore {
    private static let service = "com.titanex.vpn.device"
    private static let account = "access-token"
    static func read() throws -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let token = String(data: data, encoding: .utf8) else { throw APIError.storage }
        return token
    }
    static func save(_ token: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account]
        let attributes: [String: Any] = [kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let update = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if update == errSecItemNotFound {
            var item = query
            attributes.forEach { item[$0.key] = $0.value }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw APIError.storage }
        } else if update != errSecSuccess { throw APIError.storage }
    }
}

@MainActor
final class DeviceAPI {
    private let base = URL(string: "https://titanexx.shop/titan-api")!
    private let redirectDelegate = NoRedirect()
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: redirectDelegate, delegateQueue: nil)
    }()
    private let decoder = JSONDecoder()

    private func request<T: Decodable>(_ path: String, method: String = "GET", token: String? = nil, body: Data? = nil) async throws -> T {
        guard path.hasPrefix("/api/v1/"), !path.contains(".."), let url = URL(string: base.absoluteString + path), url.scheme == "https" else { throw APIError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body { request.httpBody = body; request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        if http.statusCode == 401 { throw APIError.unauthorized }
        guard (200...299).contains(http.statusCode) else { throw APIError.server(http.statusCode) }
        guard data.count <= 1_000_000 else { throw APIError.invalidResponse }
        return try decoder.decode(T.self, from: data)
    }

    private func token() async throws -> String {
        if let existing = try CredentialStore.read() { return existing }
        let name = String(UIDevice.current.model.prefix(80))
        let body = try JSONSerialization.data(withJSONObject: ["name": name])
        let registration: DeviceRegistration = try await request("/api/v1/devices/register", method: "POST", body: body)
        try CredentialStore.save(registration.accessToken)
        UserDefaults.standard.set(registration.deviceID, forKey: "titanex.deviceID")
        return registration.accessToken
    }

    func deviceID() async throws -> String? {
        let accessToken = try await token()
        let device: DeviceInfo = try await request("/api/v1/devices/me", token: accessToken)
        if let identifier = device.id ?? device.deviceID {
            UserDefaults.standard.set(identifier, forKey: "titanex.deviceID")
            return identifier
        }
        return UserDefaults.standard.string(forKey: "titanex.deviceID")
    }

    func subscription() async throws -> AssignmentResponse.Subscription? {
        let accessToken = try await token()
        let result: AssignmentResponse = try await request("/api/v1/devices/me/subscription", token: accessToken)
        if result.status == "none" { return nil }
        guard result.status == "active", let subscription = result.subscription,
              subscription.source == "admin_test", subscription.url.scheme?.lowercased() == "https",
              subscription.url.host != nil, subscription.url.user == nil, subscription.url.password == nil,
              let expiry = Self.date(subscription.expiresAt), expiry > Date() else { throw APIError.invalidSubscription }
        return subscription
    }

    func catalog() async throws -> Catalog {
        try await request("/api/v1/public/catalog")
    }

    static func date(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }
        return ISO8601DateFormatter().date(from: string)
    }
}
