import SwiftUI

@main
struct TitanexVPNApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.tunnel)
                .task {
                    do { try await model.tunnel.load() }
                    catch { model.connectionError = "Не удалось получить состояние VPN." }
                    await model.refresh()
                }
        }
    }
}
