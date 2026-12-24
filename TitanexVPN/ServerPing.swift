import Foundation
import Combine
import SwiftyXrayKit

enum ServerPingResult: Sendable {
    case available(Int)
    case failed
    case unverified
}

@MainActor
final class ServerPing: ObservableObject {
    @Published private(set) var results: [String: ServerPingResult] = [:]
    @Published private(set) var completed = 0
    @Published private(set) var total = 0
    @Published private(set) var running = false
    @Published var message: String?
    private var generation = 0

    func start(servers: [ServerLocation], url: String, timeoutSeconds: Int) {
        guard !running, !servers.isEmpty else { return }
        guard let target = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
              target.scheme?.lowercased() == "https", target.host != nil,
              target.user == nil, target.password == nil else {
            message = "Укажите корректный HTTPS-адрес в настройках задержки."
            return
        }
        let timeout = max(1, min(timeoutSeconds, 30))
        generation += 1
        let current = generation
        results = [:]; completed = 0; total = servers.count; running = true; message = nil
        Task {
            for server in servers {
                guard current == generation else { return }
                let result = await PingEngine.shared.measure(link: server.link, url: target, timeout: timeout)
                guard current == generation else { return }
                results[server.id] = result
                completed += 1
                if case .unverified = result {
                    message = "Не удалось подтвердить проверку через сервер. Непроверенные локации обозначены серым."
                }
            }
            running = false
        }
    }

    func cancel() {
        guard running else { return }
        generation += 1
        results = [:]; running = false
        message = "Проверка остановлена: состояние VPN или список серверов изменился."
    }
}

// LibXray keeps a process-global core. Run one probe at a time in the app process;
// the VPN tunnel uses a separate iOS extension process and its own core.
private final class PingEngine {
    static let shared = PingEngine()
    private let lock = NSLock()
    private var busy = false

    private func acquire() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !busy else { return false }
        busy = true
        return true
    }
    private func release() { lock.lock(); busy = false; lock.unlock() }

    func measure(link: String, url: URL, timeout: Int) async -> ServerPingResult {
        guard acquire() else { return .unverified }
        return await withCheckedContinuation { continuation in
            let result = PingCompletion(continuation)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(timeout)) {
                result.finish(.unverified)
            }
            Task.detached(priority: .utility) {
                let value = await self.run(link: link, url: url, timeout: timeout)
                self.release()
                result.finish(value)
            }
        }
    }

    private func run(link: String, url: URL, timeout: Int) async -> ServerPingResult {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ping-\(UUID().uuidString)", isDirectory: true)
        var started = false
        defer {
            if started { try? SwiftyXray.stop() }
            try? FileManager.default.removeItem(at: directory)
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            guard let port = try SwiftyXray.getFreePorts(1).first, (1...65535).contains(port) else { return .unverified }
            let json = try SwiftyXray.xrayShareLinkToJson(url: link)
            guard let data = json.data(using: .utf8),
                  let converted = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var outbound = (converted["outbounds"] as? [[String: Any]])?.first,
                  let protocolName = outbound["protocol"] as? String,
                  ["vless", "vmess"].contains(protocolName.lowercased()) else { return .unverified }
            // This converter stores the link fragment (display name) as sendThrough;
            // Xray interprets that field as a source IP, so it must not be used here.
            outbound.removeValue(forKey: "sendThrough")
            // Exactly one outbound and no routing fallback: the request must use this profile.
            let inbound: [String: Any] = ["listen": "127.0.0.1", "port": port, "protocol": "http", "settings": [String: Any]()]
            let config: [String: Any] = [
                "log": ["loglevel": "none"],
                "inbounds": [inbound],
                "outbounds": [outbound],
            ]
            let configData = try JSONSerialization.data(withJSONObject: config)
            let configURL = directory.appendingPathComponent("config.json")
            try configData.write(to: configURL, options: .atomic)
            started = true
            try SwiftyXray.run(dataDir: directory.path, configPath: configURL.path)
            return await HTTPProxyProbe.perform(url: url, port: port, timeout: timeout)
        } catch { return .unverified }
    }
}

private final class PingCompletion {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ServerPingResult, Never>?
    init(_ continuation: CheckedContinuation<ServerPingResult, Never>) { self.continuation = continuation }
    func finish(_ result: ServerPingResult) {
        lock.lock()
        let current = continuation
        continuation = nil
        lock.unlock()
        current?.resume(returning: result)
    }
}

private final class HTTPProxyProbe: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    private let port: Int
    private let start = DispatchTime.now().uptimeNanoseconds
    private var proxyConfirmed = false
    private var statusCode: Int?
    private var received = 0
    private var continuation: CheckedContinuation<ServerPingResult, Never>?
    private var session: URLSession?

    private init(port: Int, continuation: CheckedContinuation<ServerPingResult, Never>) {
        self.port = port; self.continuation = continuation
    }

    static func perform(url: URL, port: Int, timeout: Int) async -> ServerPingResult {
        await withCheckedContinuation { continuation in
            let delegate = HTTPProxyProbe(port: port, continuation: continuation)
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.httpCookieStorage = nil
            config.timeoutIntervalForRequest = TimeInterval(timeout)
            config.timeoutIntervalForResource = TimeInterval(timeout)
            // CFNetwork's HTTPS proxy constants are unavailable on iOS; these are their
            // documented dictionary keys. Metrics below reject a direct connection.
            config.connectionProxyDictionary = [
                "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": port,
                "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": port,
            ]
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
            delegate.session = session
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: TimeInterval(timeout))
            request.httpMethod = "GET"
            session.dataTask(with: request).resume()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        proxyConfirmed = metrics.transactionMetrics.contains {
            $0.isProxyConnection && $0.remoteAddress == "127.0.0.1" && $0.remotePort == port
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        statusCode = (response as? HTTPURLResponse)?.statusCode
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        received += data.count
        if received > 65_536 { dataTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result: ServerPingResult
        if !proxyConfirmed { result = .unverified }
        else if error != nil { result = .failed }
        else if let code = statusCode, (200...299).contains(code) {
            let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            result = .available(max(1, Int(elapsed)))
        } else { result = .failed }
        let completion = continuation
        continuation = nil
        session.finishTasksAndInvalidate()
        self.session = nil
        completion?.resume(returning: result)
    }
}
