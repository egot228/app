import SwiftUI
import NetworkExtension

@MainActor
final class AppModel: ObservableObject {
    @Published var subscription: AssignmentResponse.Subscription?
    @Published var deviceID: String? = UserDefaults.standard.string(forKey: "titanex.deviceID")
    @Published var plans: [Catalog.Plan] = []
    @Published var servers: [ServerLocation] = []
    @Published var serverError: String?
    @Published var error: String?
    @Published var isLoading = false
    @Published var selectedServerID: String? = UserDefaults.standard.string(forKey: "titanex.selectedServer") {
        didSet { UserDefaults.standard.set(selectedServerID, forKey: "titanex.selectedServer") }
    }
    @Published var connectionError: String?
    @Published var isConnecting = false
    let tunnel = TunnelController()
    private let api = DeviceAPI()
    private let loader = SubscriptionLoader()

    func connect() async {
        guard !isConnecting, let selectedServerID else { return }
        isConnecting = true
        defer { isConnecting = false }
        do {
            guard let assignment = try await api.subscription(), let end = DeviceAPI.date(assignment.expiresAt) else { throw APIError.invalidSubscription }
            let current = try await loader.load(assignment.url)
            guard let server = current.first(where: { $0.id == selectedServerID }) else { throw APIError.invalidSubscription }
            subscription = assignment
            servers = current
            connectionError = nil
            try await tunnel.start(link: server.link, expiresAt: end)
        } catch { connectionError = "Не удалось подключиться: " + error.localizedDescription }
    }

    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            subscription = try await api.subscription()
            deviceID = (try? await api.deviceID()) ?? UserDefaults.standard.string(forKey: "titanex.deviceID")
            error = nil
            if let subscription {
                do { servers = try await loader.load(subscription.url); serverError = nil }
                catch { servers = []; serverError = "Не удалось загрузить список серверов." }
            } else { servers = []; serverError = nil; tunnel.stop() }
            if selectedServerID == nil { selectedServerID = servers.first?.id }
            else if !servers.contains(where: { $0.id == selectedServerID }) { selectedServerID = servers.first?.id; tunnel.stop() }
        } catch {
            subscription = nil
            servers = []
            serverError = nil
            self.error = error.localizedDescription
            if let apiError = error as? APIError, case .unauthorized = apiError { tunnel.stop() }
        }
        do { plans = try await api.catalog().plans }
        catch { plans = [] }
    }
}

private enum Style {
    static let lime = Color(red: 0.78, green: 0.95, blue: 0.31)
    static let ground = Color(uiColor: .systemGroupedBackground)
}

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        TabView {
            HomeView().tabItem { Label("Главная", systemImage: "house") }
            ServersView().tabItem { Label("Серверы", systemImage: "server.rack") }
            PlansView().tabItem { Label("Тарифы", systemImage: "shield") }
            SettingsView().tabItem { Label("Настройки", systemImage: "gearshape") }
        }
        .tint(Color(red: 0.18, green: 0.30, blue: 0.05))
    }
}

private struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var tunnel: TunnelController
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Titanex VPN").font(.largeTitle.bold())
                    GroupBox {
                        VStack(spacing: 18) {
                            Button {
                                if tunnel.status == .connected || tunnel.status == .connecting || tunnel.status == .reasserting { tunnel.stop() }
                                else { Task { await model.connect() } }
                            } label: {
                                Image(systemName: "power").font(.system(size: 45, weight: .semibold))
                                    .frame(width: 110, height: 110).background(Style.lime, in: Circle()).foregroundStyle(.black)
                            }.disabled(model.isConnecting || (model.selectedServerID == nil && tunnel.status != .connected))
                            Text(tunnel.status == .connected ? "Подключено" : (model.isConnecting || tunnel.status == .connecting ? "Подключение…" : "Не подключено")).font(.title3.bold())
                            Text(model.servers.first(where: { $0.id == model.selectedServerID })?.title ?? "Выберите сервер").font(.subheadline).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity).padding(.vertical, 24)
                    }
                    GroupBox("Подписка") {
                        HStack {
                            Text(model.subscription == nil ? "Нет активной подписки" : "Подписка активна")
                            Spacer()
                            if model.isLoading { ProgressView() }
                        }.padding(.vertical, 5)
                    }
                    if let error = model.connectionError ?? model.error { Text(error).font(.footnote).foregroundStyle(.secondary) }
                }.padding(20)
            }.background(Style.ground).toolbar(.hidden, for: .navigationBar)
        }
    }
}

private struct ServersView: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        NavigationStack {
            List {
                Section("Подписка") {
                    if let subscription = model.subscription, let date = DeviceAPI.date(subscription.expiresAt) {
                        Label("Подписка активна", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        LabeledContent("Действует до", value: date.formatted(date: .long, time: .omitted))
                    } else {
                        Text(model.error ?? "Подписка не назначена").foregroundStyle(.secondary)
                    }
                    Button { Task { await model.refresh() } } label: {
                        Label(model.isLoading ? "Обновляем…" : "Обновить подписку", systemImage: "arrow.clockwise")
                    }.disabled(model.isLoading)
                }
                Section("Локации") {
                    if let error = model.serverError { Text(error).foregroundStyle(.secondary) }
                    else if model.servers.isEmpty { Text("Серверы не найдены").foregroundStyle(.secondary) }
                    ForEach(model.servers) { server in
                        Button {
                            if model.selectedServerID != server.id { model.tunnel.stop(); model.selectedServerID = server.id }
                        } label: {
                            HStack {
                                Image(systemName: "server.rack").foregroundStyle(.green)
                                VStack(alignment: .leading) {
                                    Text(server.title)
                                    Text(server.protocolName).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if model.selectedServerID == server.id { Image(systemName: "checkmark") }
                            }
                        }.foregroundStyle(.primary)
                    }
                }
            }.navigationTitle("Серверы")
        }
    }
}

private struct PlansView: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        NavigationStack {
            List {
                Section("Моя подписка") {
                    if let subscription = model.subscription, let date = DeviceAPI.date(subscription.expiresAt) {
                        LabeledContent("Статус", value: "Активна")
                        LabeledContent("Действует до", value: date.formatted(date: .long, time: .omitted))
                    } else { Text(model.error ?? "Подписка не назначена").foregroundStyle(.secondary) }
                }
                Section("Тарифы") {
                    if model.plans.isEmpty { Text("Тарифы пока недоступны").foregroundStyle(.secondary) }
                    ForEach(model.plans) { plan in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(plan.title).font(.headline)
                                Spacer()
                                Text((Double(plan.priceMinor) / 100).formatted(.currency(code: plan.currency)))
                            }
                            if let description = plan.description, !description.isEmpty {
                                Text(description).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical, 3)
                    }
                    Text("Покупка в приложении ещё не настроена.").font(.footnote).foregroundStyle(.secondary)
                }
            }.navigationTitle("Тарифы")
                .refreshable { await model.refresh() }
        }
    }
}

private struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        NavigationStack {
            List {
                Section("Устройство") {
                    if let id = model.deviceID {
                        Text(id).font(.footnote.monospaced()).textSelection(.enabled)
                    } else { Text("Идентификатор недоступен").foregroundStyle(.secondary) }
                    Button("Обновить состояние") { Task { await model.refresh() } }.disabled(model.isLoading)
                }
                Section("О приложении") {
                    LabeledContent("Название", value: "Titanex VPN")
                    Text("iOS-версия находится в разработке.").font(.footnote).foregroundStyle(.secondary)
                }
            }.navigationTitle("Настройки")
        }
    }
}
