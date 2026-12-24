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
        let freeActivationAvailable: Bool?
        enum CodingKeys: String, CodingKey {
            case id, title, currency, description
            case priceMinor = "price_minor", durationDays = "duration_days", freeActivationAvailable = "free_activation_available"
        }
    }
    let plans: [Plan]
}

struct ActivationResult: Decodable { let status: String }
struct PaymentCreated: Decodable {
    let paymentID: String
    let checkoutURL: String
    enum CodingKeys: String, CodingKey { case paymentID = "payment_id", checkoutURL = "checkout_url" }
}
struct PaymentStatus: Decodable {
    let status: String
    let fulfillmentStatus: String?
    enum CodingKeys: String, CodingKey { case status, fulfillmentStatus = "fulfillment_status" }
}
private struct PushResponse: Decodable { let ok: Bool }
struct SupportTicket: Decodable, Identifiable {
    struct Message: Decodable, Identifiable {
        let id: String
        let author: String
        let body: String
        let createdAt: String
        enum CodingKeys: String, CodingKey { case id, author, body, createdAt = "created_at" }
    }
    let id: String
    let subject: String
    let status: String
    let messages: [Message]?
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
    private static var registrationTask: Task<String, Error>?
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
        if let pending = Self.registrationTask { return try await pending.value }
        let task = Task { @MainActor in
            let name = String(UIDevice.current.model.prefix(80))
            let body = try JSONSerialization.data(withJSONObject: ["name": name])
            let registration: DeviceRegistration = try await self.request("/api/v1/devices/register", method: "POST", body: body)
            try CredentialStore.save(registration.accessToken)
            UserDefaults.standard.set(registration.deviceID, forKey: "titanex.deviceID")
            return registration.accessToken
        }
        Self.registrationTask = task
        defer { Self.registrationTask = nil }
        return try await task.value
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
              ["admin_test", "free_plan", "paid_plan"].contains(subscription.source), subscription.url.scheme?.lowercased() == "https",
              subscription.url.host != nil, subscription.url.user == nil, subscription.url.password == nil,
              let expiry = Self.date(subscription.expiresAt), expiry > Date() else { throw APIError.invalidSubscription }
        return subscription
    }

    func catalog() async throws -> Catalog {
        try await request("/api/v1/public/catalog")
    }

    func activateFree(planID: String) async throws -> ActivationResult {
        let body = try JSONSerialization.data(withJSONObject: ["plan_id": planID])
        return try await request("/api/v1/subscriptions/free", method: "POST", token: try await token(), body: body)
    }

    func createPayment(planID: String, email: String) async throws -> PaymentCreated {
        let body = try JSONSerialization.data(withJSONObject: ["plan_id": planID, "email": email])
        let result: PaymentCreated = try await request("/api/v1/payments", method: "POST", token: try await token(), body: body)
        guard UUID(uuidString: result.paymentID) != nil else {
            throw APIError.invalidResponse
        }
        return result
    }

    func payment(id: String) async throws -> PaymentStatus {
        guard UUID(uuidString: id) != nil else { throw APIError.invalidResponse }
        return try await request("/api/v1/payments/\(id)", token: try await token())
    }

    func registerPushToken(_ value: String, appID: String, environment: String) async throws {
        guard !value.isEmpty, value.count <= 512, ["development", "production"].contains(environment) else { throw APIError.invalidResponse }
        let body = try JSONSerialization.data(withJSONObject: ["platform": "ios", "token": value, "app_id": appID, "environment": environment])
        let response: PushResponse = try await request("/api/v1/devices/me/push-token", method: "POST", token: try await token(), body: body)
        guard response.ok else { throw APIError.invalidResponse }
    }

    func tickets() async throws -> [SupportTicket] {
        try await request("/api/v1/support/tickets", token: try await token())
    }

    func ticket(id: String) async throws -> SupportTicket {
        guard UUID(uuidString: id) != nil else { throw APIError.invalidResponse }
        return try await request("/api/v1/support/tickets/\(id)", token: try await token())
    }

    func createTicket(subject: String, message: String) async throws -> SupportTicket {
        let body = try JSONSerialization.data(withJSONObject: ["subject": subject, "message": message])
        return try await request("/api/v1/support/tickets", method: "POST", token: try await token(), body: body)
    }

    func reply(id: String, message: String) async throws -> SupportTicket {
        guard UUID(uuidString: id) != nil else { throw APIError.invalidResponse }
        let body = try JSONSerialization.data(withJSONObject: ["message": message])
        return try await request("/api/v1/support/tickets/\(id)/messages", method: "POST", token: try await token(), body: body)
    }

    static func date(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }
        return ISO8601DateFormatter().date(from: string)
    }
}
