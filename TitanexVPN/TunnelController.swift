import Foundation
import NetworkExtension
import Combine

@MainActor
final class TunnelController: ObservableObject {
    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var connectedDate: Date?
    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateStatus() }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    func load() async throws {
        let managers: [NETunnelProviderManager] = try await withCheckedThrowingContinuation { continuation in
            NETunnelProviderManager.loadAllFromPreferences { managers, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: managers ?? []) }
            }
        }
        let identifier = (Bundle.main.bundleIdentifier ?? "") + ".PacketTunnel"
        manager = managers.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == identifier }
        updateStatus()
    }

    func start(link: String, expiresAt: Date) async throws {
        guard expiresAt > Date() else { throw APIError.invalidSubscription }
        let item = manager ?? NETunnelProviderManager()
        let config = NETunnelProviderProtocol()
        config.providerBundleIdentifier = (Bundle.main.bundleIdentifier ?? "") + ".PacketTunnel"
        config.serverAddress = "Titanex VPN"
        item.protocolConfiguration = config
        item.localizedDescription = "Titanex VPN"
        item.isEnabled = true
        // The server link is supplied only at launch, so on-demand restarts cannot use stale credentials.
        item.isOnDemandEnabled = false
        item.onDemandRules = nil
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            item.saveToPreferences { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: ()) }
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            item.loadFromPreferences { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: ()) }
            }
        }
        manager = item
        guard let session = item.connection as? NETunnelProviderSession else { throw APIError.invalidResponse }
        try session.startTunnel(options: ["serverLink": link as NSString, "expiresAt": NSNumber(value: expiresAt.timeIntervalSince1970)])
        updateStatus()
    }

    func stop() { manager?.connection.stopVPNTunnel(); updateStatus() }
    private func updateStatus() {
        status = manager?.connection.status ?? .disconnected
        connectedDate = manager?.connection.connectedDate
    }
}
