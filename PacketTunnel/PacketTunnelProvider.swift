import Foundation
import NetworkExtension
import SwiftyXrayKit

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private var bridge: XrayBridge?
    private var expiryTimer: DispatchSourceTimer?
    private var configurationURL: URL?

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        guard let link = options?["serverLink"] as? String,
              let expiry = options?["expiresAt"] as? NSNumber,
              expiry.doubleValue > Date().timeIntervalSince1970,
              link.lowercased().hasPrefix("vless://") || link.lowercased().hasPrefix("vmess://") else {
            completionHandler(NSError(domain: "TitanexTunnel", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Откройте приложение и заново подключите активную подписку."]))
            return
        }
        let network = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.255.0"])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        network.ipv4Settings = ipv4
        let ipv6 = NEIPv6Settings(addresses: ["fd00:198:18::1"], networkPrefixLengths: [64])
        ipv6.includedRoutes = [NEIPv6Route.default()]
        network.ipv6Settings = ipv6
        network.dnsSettings = NEDNSSettings(servers: ["1.1.1.1", "8.8.8.8"])
        network.mtu = 1500
        setTunnelNetworkSettings(network) { [weak self] error in
            guard let self else { completionHandler(NSError(domain: "TitanexTunnel", code: 2)); return }
            if let error { completionHandler(error); return }
            do {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xray", isDirectory: true)
                try? FileManager.default.removeItem(at: directory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
                let configURL = directory.appendingPathComponent("config.json")
                self.configurationURL = configURL
                let bridge = XrayBridge(packetFlow: self.packetFlow)
                try bridge.start(config: .url(link), dataDir: directory, finalConfigPath: configURL, preset: .mobile, configTransform: { configuration in
                    var result = configuration
                    if let outbounds = configuration["outbounds"] as? [[String: Any]] {
                        result["outbounds"] = outbounds.map { outbound in
                            var value = outbound
                            // Share-link conversion puts the display name in sendThrough,
                            // but Xray treats it as a source address.
                            value.removeValue(forKey: "sendThrough")
                            return value
                        }
                    }
                    return result
                })
                self.bridge = bridge
                let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                timer.schedule(deadline: .now() + max(0, expiry.doubleValue - Date().timeIntervalSince1970))
                timer.setEventHandler { [weak self] in
                    self?.cancelTunnelWithError(NSError(domain: "TitanexTunnel", code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "Срок подписки истёк."]))
                }
                self.expiryTimer = timer
                timer.resume()
                completionHandler(nil)
            } catch {
                self.bridge?.stop()
                self.bridge = nil
                try? FileManager.default.removeItem(at: self.directoryURL())
                completionHandler(NSError(domain: "TitanexTunnel", code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "Не удалось запустить VPN-ядро."]))
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        expiryTimer?.cancel()
        expiryTimer = nil
        bridge?.stop()
        bridge = nil
        if let url = configurationURL { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        configurationURL = nil
        completionHandler()
    }

    private func directoryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("xray", isDirectory: true)
    }
}
