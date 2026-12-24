import SwiftUI
import NetworkExtension

@MainActor
final class AppModel: ObservableObject {
    @Published var subscription: AssignmentResponse.Subscription?
    @Published var deviceID: String? = UserDefaults.standard.string(forKey: "titanex.deviceID")
    @Published var plans: [Catalog.Plan] = []
    @Published var servers: [ServerLocation] = []
    @Published var usedTraffic: Int64?
    @Published var totalTraffic: Int64?
    @Published var serverError: String?
    @Published var error: String?
    @Published var isLoading = false
    @Published var selectedServerID: String? = UserDefaults.standard.string(forKey: "titanex.selectedServer") {
        didSet { UserDefaults.standard.set(selectedServerID, forKey: "titanex.selectedServer") }
    }
    @Published var connectionError: String?
    @Published var isConnecting = false
    @Published var pendingPaymentID: String? = UserDefaults.standard.string(forKey: "titanex.paymentID") {
        didSet { UserDefaults.standard.set(pendingPaymentID, forKey: "titanex.paymentID") }
    }
    @Published var paymentMessage: String?
    @Published var paymentBusy = false
    let tunnel = TunnelController()
    let api = DeviceAPI()
    private let loader = SubscriptionLoader()

    func connect() async {
        guard !isConnecting, let selectedServerID else { return }
        isConnecting = true
        defer { isConnecting = false }
        do {
            guard let assignment = try await api.subscription(), let end = DeviceAPI.date(assignment.expiresAt) else { throw APIError.invalidSubscription }
            let current = try await loader.load(assignment.url)
            guard let server = current.servers.first(where: { $0.id == selectedServerID }) else { throw APIError.invalidSubscription }
            subscription = assignment
            servers = current.servers
            usedTraffic = current.used
            totalTraffic = current.total
            connectionError = nil
            try await tunnel.start(link: server.link, expiresAt: end)
        } catch { connectionError = "Не удалось подключиться: " + error.localizedDescription }
    }

    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let assignment = try await api.subscription()
            deviceID = (try? await api.deviceID()) ?? UserDefaults.standard.string(forKey: "titanex.deviceID")
            if let previous = subscription, previous.url != assignment?.url {
                servers = []; selectedServerID = nil; usedTraffic = nil; totalTraffic = nil
                tunnel.stop()
            }
            subscription = assignment
            error = nil
            if let assignment {
                do {
                    let loaded = try await loader.load(assignment.url)
                    servers = loaded.servers
                    usedTraffic = loaded.used
                    totalTraffic = loaded.total
                    serverError = nil
                    if selectedServerID == nil { selectedServerID = servers.first?.id }
                    else if !servers.contains(where: { $0.id == selectedServerID }) { selectedServerID = servers.first?.id; tunnel.stop() }
                } catch { serverError = "Не удалось загрузить список серверов. Проверьте соединение и обновите подписку." }
            } else {
                servers = []; selectedServerID = nil; usedTraffic = nil; totalTraffic = nil; serverError = nil; tunnel.stop()
            }
        } catch {
            self.error = error.localizedDescription
            if let apiError = error as? APIError {
                switch apiError {
                case .unauthorized, .invalidSubscription:
                    subscription = nil; servers = []; selectedServerID = nil
                    usedTraffic = nil; totalTraffic = nil; tunnel.stop()
                default: break
                }
            }
        }
        do { plans = try await api.catalog().plans }
        catch { if plans.isEmpty { self.error = self.error ?? "Не удалось загрузить тарифы." } }
    }

    func expireIfNeeded() {
        guard let value = subscription, let end = DeviceAPI.date(value.expiresAt), end <= Date() else { return }
        subscription = nil; servers = []; selectedServerID = nil
        usedTraffic = nil; totalTraffic = nil; tunnel.stop()
        error = "Срок подписки истёк. Обновите состояние или продлите тариф."
    }

    func buy(_ plan: Catalog.Plan, email: String) async -> URL? {
        guard !paymentBusy, pendingPaymentID == nil else { return nil }
        paymentBusy = true; paymentMessage = nil
        defer { paymentBusy = false }
        do {
            if plan.priceMinor == 0 {
                guard plan.freeActivationAvailable == true else { paymentMessage = "Бесплатная активация сейчас недоступна."; return nil }
                let result = try await api.activateFree(planID: plan.id)
                if result.status == "active" { paymentMessage = "Тариф активирован."; await refresh() }
                else if result.status == "awaiting_provisioning" { paymentMessage = "Тариф оформлен, доступ ожидает выдачи." }
                else { paymentMessage = "Не удалось подтвердить активацию. Проверьте статус в поддержке." }
                return nil
            }
            let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
            guard plan.priceMinor > 0, plan.currency == "RUB", address.count <= 254,
                  address.contains("@"), !address.contains(" "), address.split(separator: "@").count == 2 else {
                paymentMessage = "Укажите корректный адрес электронной почты."; return nil
            }
            let payment = try await api.createPayment(planID: plan.id, email: address)
            pendingPaymentID = payment.paymentID
            guard let url = URL(string: payment.checkoutURL), url.scheme?.lowercased() == "https", url.host != nil,
                  url.user == nil, url.password == nil else {
                paymentMessage = "Платёж создан, но ссылка оплаты некорректна. Проверьте статус платежа."; return nil
            }
            paymentMessage = "Платёж создан. После оплаты проверьте его статус."
            return url
        } catch {
            paymentMessage = plan.priceMinor == 0 ? "Не удалось активировать тариф. Попробуйте позже." : "Не удалось создать платёж. Перед повтором уточните его статус в поддержке."
            return nil
        }
    }

    func checkPayment() async {
        guard !paymentBusy, let id = pendingPaymentID else { return }
        paymentBusy = true
        defer { paymentBusy = false }
        do {
            let payment = try await api.payment(id: id)
            switch payment.status {
            case "CONFIRMED":
                pendingPaymentID = nil
                paymentMessage = payment.fulfillmentStatus == "awaiting_provisioning" ? "Оплата подтверждена, доступ ожидает выдачи." : "Оплата подтверждена."
                await refresh()
            case "PENDING": paymentMessage = "Ожидается подтверждение оплаты."
            case "FAILED", "CANCELLED", "EXPIRED": pendingPaymentID = nil; paymentMessage = "Платёж не завершён: \(payment.status)."
            default: paymentMessage = "Статус платежа: \(payment.status)."
            }
        } catch { paymentMessage = "Не удалось проверить платёж. Попробуйте ещё раз." }
    }
}

private enum Style {
    static let night = Color(red: 7/255, green: 20/255, blue: 38/255)
    static let panel = Color(red: 20/255, green: 44/255, blue: 68/255)
    static let muted = Color(red: 163/255, green: 182/255, blue: 202/255)
    static let cyan = Color(red: 96/255, green: 227/255, blue: 235/255)
    static let border = Color(red: 51/255, green: 79/255, blue: 105/255)
}

struct ContentView: View {
    @State private var tab = 0
    var body: some View {
        TabView(selection: $tab) {
            HomeView(tab: $tab).tabItem { Label("Главная", systemImage: "house") }.tag(0)
            ServersView().tabItem { Label("Серверы", systemImage: "globe") }.tag(1)
            ProfileView().tabItem { Label("Профиль", systemImage: "person") }.tag(2)
        }
        .tint(Style.cyan).preferredColorScheme(.dark)
    }
}

private struct PageBackground<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        ZStack { Style.night.ignoresSafeArea(); content }
            .foregroundStyle(.white)
    }
}

private struct Panel<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        content.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(LinearGradient(colors: [Color(red: 32/255, green: 58/255, blue: 83/255), Style.panel], startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Style.border, lineWidth: 1))
    }
}

private struct Header: View {
    var body: some View {
        HStack {
            Text("TITANEX").font(.headline.weight(.bold)).tracking(6)
            Spacer()
            NavigationLink { SettingsView() } label: {
                Image(systemName: "gearshape").font(.system(size: 20)).frame(width: 42, height: 42)
                    .background(Style.panel, in: RoundedRectangle(cornerRadius: 12))
            }.accessibilityLabel("Настройки")
        }
    }
}

private struct ConnectButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var tunnel: TunnelController
    @State private var spinning = false
    @State private var glowing = false
    private var active: Bool { tunnel.status == .connected }
    private var busy: Bool { model.isConnecting || tunnel.status == .connecting || tunnel.status == .reasserting || tunnel.status == .disconnecting }
    var body: some View {
        Button {
            if active || tunnel.status == .connecting || tunnel.status == .reasserting { tunnel.stop() }
            else { Task { await model.connect() } }
        } label: {
            ZStack {
                Circle().fill(Style.cyan.opacity(active ? (glowing ? 0.24 : 0.10) : 0.05))
                Circle().stroke(Style.cyan.opacity(0.15), lineWidth: 1).padding(10)
                if busy { Circle().trim(from: 0, to: 0.3).stroke(Style.cyan, style: StrokeStyle(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(spinning ? 360 : 0)) }
                Circle().fill(Style.panel.gradient).overlay(Circle().stroke(active || busy ? Style.cyan : Style.muted, lineWidth: 1.5)).padding(15)
                Image(systemName: "power").font(.system(size: 51, weight: .medium))
            }.frame(width: 166, height: 166)
        }
        .buttonStyle(.plain)
        .disabled(model.selectedServerID == nil && !active && !busy)
        .accessibilityLabel(active ? "Отключить VPN" : "Подключить VPN")
        .onAppear { startAnimation() }
        .onChange(of: reduceMotion) { _ in startAnimation() }
    }
    private func startAnimation() {
        if reduceMotion { spinning = false; glowing = false; return }
        withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) { spinning = true }
        withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) { glowing = true }
    }
}

private struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var tunnel: TunnelController
    @Binding var tab: Int
    private var active: Bool { tunnel.status == .connected }
    private var statusText: String {
        if model.isConnecting || tunnel.status == .connecting { return "Подключаемся" }
        if tunnel.status == .reasserting { return "Переподключаемся" }
        if tunnel.status == .disconnecting { return "Отключаемся" }
        return active ? "Подключено" : "Не подключено"
    }
    var body: some View {
        NavigationStack {
            PageBackground {
                ScrollView {
                    VStack(spacing: 12) {
                        Header()
                        Text("ЛИЧНОЕ ПОДКЛЮЧЕНИЕ").font(.caption2).tracking(2).foregroundStyle(Style.muted).padding(.top, 15)
                        Image("TitanWolf").resizable().scaledToFill().frame(width: 96, height: 96).clipShape(Circle())
                        Text("●  \(statusText)").font(.title2.bold()).foregroundStyle(active ? Style.cyan : .white)
                        Text(active ? "Ваше соединение защищено" : "Ваш быстрый путь в сеть").font(.subheadline).foregroundStyle(Style.muted)
                        if active, let date = tunnel.connectedDate {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                Text(duration(context.date.timeIntervalSince(date))).font(.caption.monospacedDigit()).foregroundStyle(Style.cyan)
                            }
                        }
                        ConnectButton().padding(.top, 10)
                        Text(active ? "Отключить" : (model.isConnecting ? "Подключаемся…" : "Подключить")).font(.title3.bold())
                        HStack { Text("Локация").font(.headline); Spacer(); Button("Изменить") { tab = 1 }.foregroundStyle(Style.muted) }.padding(.top, 16)
                        Button { tab = 1 } label: {
                            Panel { HStack(spacing: 14) {
                                Image(systemName: "globe").font(.title2).foregroundStyle(Style.cyan)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(model.servers.first(where: { $0.id == model.selectedServerID })?.title ?? "Выбрать сервер").font(.subheadline.bold()).lineLimit(1)
                                    Text("Текущая локация").font(.caption).foregroundStyle(Style.muted)
                                }
                                Spacer(); Image(systemName: "chevron.right").font(.caption)
                            } }
                        }.buttonStyle(.plain)
                        Divider().overlay(Style.border).padding(.top, 4)
                        HStack(spacing: 14) {
                            Image(systemName: "arrow.up.arrow.down").foregroundStyle(Style.muted)
                            VStack(alignment: .leading, spacing: 4) { Text("Использовано трафика").font(.caption.bold()); Text(traffic(model.usedTraffic)).font(.subheadline.bold()) }
                            Spacer(); Text(trafficLimit(model.totalTraffic)).font(.caption.bold()).padding(8).overlay(RoundedRectangle(cornerRadius: 8).stroke(Style.muted))
                        }
                        if let error = model.connectionError ?? model.error { Text(error).font(.caption).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading) }
                    }.padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 20)
                }
            }.toolbar(.hidden, for: .navigationBar)
        }
    }
}

private struct ServersView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var tunnel: TunnelController
    @StateObject private var pinger = ServerPing()
    @AppStorage("titanex.ping.url") private var pingURL = "https://www.gstatic.com/generate_204"
    @AppStorage("titanex.ping.timeout") private var pingTimeout = 3
    @State private var showPlans = false
    var body: some View {
        NavigationStack {
            PageBackground {
                VStack(alignment: .leading, spacing: 16) {
                    Header()
                    HStack {
                        Text(model.subscription == nil && !model.isLoading ? "Тарифы" : "Серверы").font(.title2.bold())
                        Spacer()
                        Button { Task { await model.refresh() } } label: { Label(model.isLoading ? "Обновляем…" : "Обновить", systemImage: "arrow.clockwise") }
                            .disabled(model.isLoading).font(.subheadline).foregroundStyle(Style.muted)
                    }.padding(.top, 18)
                    if let error = model.serverError ?? model.error { Text(error).font(.caption).foregroundStyle(.red) }
                    if model.subscription == nil && !model.isLoading && model.error == nil {
                        Button("Выбрать тариф") { showPlans = true }.buttonStyle(PrimaryButton())
                    } else if model.servers.isEmpty {
                        Text(model.isLoading ? "Загружаем серверы…" : "Серверы не найдены").foregroundStyle(Style.muted)
                    } else {
                        HStack {
                            Text("Локации · \(model.servers.count)")
                            Spacer()
                            Button {
                                if tunnel.status == .connected || tunnel.status == .connecting || tunnel.status == .reasserting || tunnel.status == .disconnecting {
                                    pinger.message = "Отключите VPN перед проверкой задержки серверов."
                                } else {
                                    pinger.start(servers: model.servers, url: pingURL, timeoutSeconds: pingTimeout)
                                }
                            } label: {
                                Label(pinger.running ? "\(pinger.completed) / \(pinger.total)" : "Проверить задержку", systemImage: "waveform.path.ecg")
                            }.disabled(pinger.running)
                        }.font(.caption).foregroundStyle(Style.muted)
                        if let message = pinger.message { Text(message).font(.caption).foregroundStyle(Style.muted) }
                        ScrollView {
                            LazyVStack(spacing: 8) {
                                ForEach(model.servers) { server in
                                    Button {
                                        if model.selectedServerID != server.id { model.tunnel.stop(); model.selectedServerID = server.id }
                                    } label: {
                                        HStack(spacing: 14) {
                                            Image(systemName: "globe").foregroundStyle(Style.cyan)
                                            Text(server.title).lineLimit(1).font(.subheadline.bold())
                                            Spacer()
                                            let result = pinger.results[server.id]
                                            Text(pingLabel(result)).font(.caption).foregroundStyle(pingColor(result))
                                            SignalBars(result: result)
                                        }.padding(16).frame(maxWidth: .infinity).background(model.selectedServerID == server.id ? Style.panel : Style.panel.opacity(0.48), in: RoundedRectangle(cornerRadius: 16))
                                    }.buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }.padding(.horizontal, 24).padding(.top, 12)
            }.toolbar(.hidden, for: .navigationBar)
                .sheet(isPresented: $showPlans) { PlansView() }
                .onChange(of: tunnel.status) { status in
                    if status == .connected || status == .connecting || status == .reasserting || status == .disconnecting { pinger.cancel() }
                }
                .onChange(of: model.servers.map(\.id)) { _ in pinger.cancel() }
        }
    }
}

private func pingLabel(_ result: ServerPingResult?) -> String {
    guard let result else { return "—" }
    switch result {
    case .available(let milliseconds): return "\(milliseconds) мс"
    case .failed: return "Нет ответа"
    case .unverified: return "—"
    }
}

private func pingColor(_ result: ServerPingResult?) -> Color {
    guard let result else { return Style.muted }
    switch result {
    case .available: return Color(red: 0.26, green: 0.83, blue: 0.55)
    case .failed: return Color(red: 1, green: 0.36, blue: 0.39)
    case .unverified: return Style.muted
    }
}

private struct SignalBars: View {
    let result: ServerPingResult?
    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<4) { index in
                Capsule().fill(pingColor(result)).frame(width: 3, height: CGFloat(4 + index * 4))
            }
        }.frame(width: 22, height: 20)
            .accessibilityLabel(pingLabel(result))
    }
}

private struct ProfileView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showPlans = false
    var body: some View {
        NavigationStack {
            PageBackground {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Header()
                        Text("Профиль").font(.title2.bold()).padding(.top, 18)
                        Panel {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack { Text("Моя подписка"); Spacer(); Text(model.subscription == nil ? "Неактивна" : "Активна").font(.caption).foregroundStyle(Style.cyan) }
                                Text("Titanex VPN").font(.title2.bold())
                                if let assignment = model.subscription, let end = DeviceAPI.date(assignment.expiresAt) {
                                    let days = max(0, Int(ceil(end.timeIntervalSinceNow / 86400)))
                                    Text("Осталось \(days) дн.").foregroundStyle(Style.muted)
                                    ProgressView(value: min(Double(days) / 30, 1)).tint(Style.cyan)
                                    Text("До \(end.formatted(date: .long, time: .omitted))").foregroundStyle(Style.muted).font(.subheadline)
                                } else { Text("Выберите тариф").foregroundStyle(Style.muted) }
                                HStack { Text("Трафик").font(.subheadline.bold()); Spacer(); Text(trafficLimit(model.totalTraffic)).foregroundStyle(Style.muted).font(.caption) }
                                Text("Использовано: \(traffic(model.usedTraffic))").foregroundStyle(Style.muted).font(.caption)
                                if let total = model.totalTraffic, total > 0, let used = model.usedTraffic { ProgressView(value: min(Double(used) / Double(total), 1)).tint(Style.cyan) }
                                Button(model.subscription == nil ? "Выбрать тариф" : "Продлить") { showPlans = true }.buttonStyle(PrimaryButton())
                            }
                        }
                        Panel {
                            VStack(spacing: 0) {
                                Button { showPlans = true } label: { ProfileRow(icon: "square.stack.3d.up", title: "Тарифы") }
                                Divider().overlay(Style.border)
                                NavigationLink { SupportView() } label: { ProfileRow(icon: "questionmark.circle", title: "Поддержка") }
                            }
                        }
                    }.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 24)
                }
            }.toolbar(.hidden, for: .navigationBar)
                .sheet(isPresented: $showPlans) { PlansView() }
        }
    }
}

private struct ProfileRow: View {
    let icon: String
    let title: String
    var body: some View { HStack(spacing: 16) { Image(systemName: icon).foregroundStyle(Style.muted).frame(width: 24); Text(title); Spacer(); Image(systemName: "chevron.right").font(.caption) }.padding(.vertical, 12).contentShape(Rectangle()) }
}

private struct PrimaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.subheadline.bold()).foregroundStyle(Style.night).frame(maxWidth: .infinity).padding(15)
            .background(Style.cyan.opacity(configuration.isPressed ? 0.7 : 1), in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct PlansView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var selectedID: String?
    @State private var email = ""
    var selected: Catalog.Plan? { model.plans.first { $0.id == selectedID } }
    var body: some View {
        NavigationStack {
            PageBackground {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if model.plans.isEmpty { Text(model.isLoading ? "Загружаем тарифы…" : "Тарифы пока недоступны").foregroundStyle(Style.muted) }
                        ForEach(model.plans) { plan in
                            Button { selectedID = plan.id } label: {
                                Panel { HStack {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(plan.title).font(.headline)
                                        if let description = plan.description, !description.isEmpty { Text(description).font(.caption).foregroundStyle(Style.muted) }
                                        if let days = plan.durationDays, days > 0 { Text("\(days) дн.").font(.caption).foregroundStyle(Style.muted) }
                                    }
                                    Spacer()
                                    Text(plan.priceMinor == 0 ? "Бесплатно" : (Double(plan.priceMinor) / 100).formatted(.currency(code: plan.currency))).font(.subheadline.bold())
                                    Image(systemName: selectedID == plan.id ? "checkmark.circle.fill" : "circle").foregroundStyle(selectedID == plan.id ? Style.cyan : Style.muted)
                                } }
                            }.buttonStyle(.plain)
                        }
                        if (selected?.priceMinor ?? 0) > 0 {
                            TextField("Электронная почта", text: $email).textInputAutocapitalization(.never).keyboardType(.emailAddress).autocorrectionDisabled().padding(14).background(Style.panel, in: RoundedRectangle(cornerRadius: 14))
                        }
                        if let message = model.paymentMessage { Text(message).font(.caption).foregroundStyle(Style.muted) }
                        if model.pendingPaymentID != nil {
                            Button("Проверить оплату") { Task { await model.checkPayment() } }.buttonStyle(PrimaryButton()).disabled(model.paymentBusy)
                        } else {
                            Button(selected?.priceMinor == 0 ? "Активировать бесплатно" : "Перейти к оплате") {
                                guard let plan = selected else { return }
                                Task {
                                    if let url = await model.buy(plan, email: email) {
                                        openURL(url) { accepted in
                                            if !accepted { Task { @MainActor in model.paymentMessage = "Платёж создан, но открыть страницу оплаты не удалось. Проверьте статус платежа." } }
                                        }
                                    }
                                }
                            }.buttonStyle(PrimaryButton()).disabled(selected == nil || model.paymentBusy)
                        }
                    }.padding(20)
                }
            }.navigationTitle("Тарифы").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
                .task { if model.plans.isEmpty { await model.refresh() } }
        }
    }
}

private struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var push = PushManager.shared
    @AppStorage("titanex.ping.url") private var pingURL = "https://www.gstatic.com/generate_204"
    @AppStorage("titanex.ping.timeout") private var pingTimeout = 3
    var body: some View {
        PageBackground {
            List {
                Section("Подключение") {
                    LabeledContent("Ядро", value: "Xray")
                    Button("Обновить подписку") { Task { await model.refresh() } }.disabled(model.isLoading)
                }
                Section("Проверка задержки") {
                    TextField("HTTPS-адрес", text: $pingURL).textInputAutocapitalization(.never)
                        .keyboardType(.URL).autocorrectionDisabled()
                    Stepper("Таймаут: \(pingTimeout) сек.", value: $pingTimeout, in: 1...30)
                    Text("Запрос проходит через проверяемый сервер. Перед проверкой отключите VPN.").font(.footnote).foregroundStyle(Style.muted)
                }
                Section("Устройство") {
                    if let id = model.deviceID { Text(id).font(.footnote.monospaced()).textSelection(.enabled) }
                    else { Text("Идентификатор недоступен").foregroundStyle(Style.muted) }
                }
                if push.configured {
                    Section("Уведомления") {
                        Button("Включить уведомления") { Task { await push.requestPermission() } }.disabled(model.isLoading)
                        Text(push.message).font(.footnote).foregroundStyle(Style.muted)
                    }
                }
                Section("Приложение") {
                    LabeledContent("Версия", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
                    NavigationLink("Поддержка") { SupportView() }
                }
            }.listStyle(.plain).scrollContentBackground(.hidden)
        }.navigationTitle("Настройки").navigationBarTitleDisplayMode(.inline).toolbar(.visible, for: .navigationBar)
    }
}

private struct SupportView: View {
    @EnvironmentObject private var model: AppModel
    @State private var tickets: [SupportTicket] = []
    @State private var showNew = false
    @State private var error: String?
    var body: some View {
        PageBackground {
            List {
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                if tickets.isEmpty { Text("Здесь появятся ваши обращения и ответы поддержки.").foregroundStyle(Style.muted) }
                ForEach(tickets) { ticket in
                    NavigationLink { TicketView(id: ticket.id) } label: {
                        VStack(alignment: .leading, spacing: 4) { Text(ticket.subject); Text(ticket.status == "closed" ? "Закрыто" : "Открыто").font(.caption).foregroundStyle(Style.muted) }
                    }
                }
            }.listStyle(.plain).scrollContentBackground(.hidden)
        }.navigationTitle("Поддержка").navigationBarTitleDisplayMode(.inline).toolbar(.visible, for: .navigationBar)
            .toolbar { Button { showNew = true } label: { Image(systemName: "square.and.pencil") } }
            .sheet(isPresented: $showNew, onDismiss: { Task { await reload() } }) { NewTicketView() }
            .task { while !Task.isCancelled { await reload(); try? await Task.sleep(nanoseconds: 20_000_000_000) } }
            .refreshable { await reload() }
    }
    private func reload() async { do { tickets = try await model.api.tickets(); error = nil } catch { self.error = "Не удалось загрузить обращения." } }
}

private struct NewTicketView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var subject = ""
    @State private var message = ""
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        NavigationStack {
            Form {
                TextField("Тема", text: $subject).onChange(of: subject) { subject = String($0.prefix(200)) }
                TextField("Чем мы можем помочь?", text: $message, axis: .vertical).lineLimit(5...10).onChange(of: message) { message = String($0.prefix(3000)) }
                Text("Устройство будет привязано автоматически. Не отправляйте пароли и ссылки подписки.").font(.caption).foregroundStyle(.secondary)
                if let error { Text(error).foregroundStyle(.red) }
                Button("Отправить обращение") {
                    busy = true
                    Task {
                        defer { busy = false }
                        do { _ = try await model.api.createTicket(subject: subject.trimmingCharacters(in: .whitespacesAndNewlines), message: message.trimmingCharacters(in: .whitespacesAndNewlines)); dismiss() }
                        catch { self.error = "Не удалось отправить обращение." }
                    }
                }.disabled(busy || subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.navigationTitle("Новое обращение").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } } }
        }
    }
}

private struct TicketView: View {
    @EnvironmentObject private var model: AppModel
    let id: String
    @State private var ticket: SupportTicket?
    @State private var reply = ""
    @State private var error: String?
    @State private var busy = false
    var body: some View {
        PageBackground {
            VStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let ticket {
                            Text(ticket.status == "closed" ? "Закрыто" : "Открыто").font(.caption).foregroundStyle(Style.muted)
                            ForEach(ticket.messages ?? []) { message in
                                Panel { VStack(alignment: .leading, spacing: 5) { Text(message.author == "user" ? "Вы" : "Поддержка").font(.caption.bold()); Text(message.body) } }
                            }
                        }
                        if let error { Text(error).font(.caption).foregroundStyle(.red) }
                    }.padding(16)
                }
                if ticket?.status == "open" {
                    HStack {
                        TextField("Ваше сообщение", text: $reply, axis: .vertical).lineLimit(1...4).onChange(of: reply) { reply = String($0.prefix(3000)) }
                        Button("Отправить") {
                            busy = true
                            Task {
                                defer { busy = false }
                                do { ticket = try await model.api.reply(id: id, message: reply.trimmingCharacters(in: .whitespacesAndNewlines)); reply = ""; error = nil }
                                catch { self.error = "Не удалось отправить сообщение. Обращение могло быть закрыто." }
                            }
                        }.disabled(busy || reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }.padding(16).background(Style.panel)
                }
            }
        }.navigationTitle(ticket?.subject ?? "Переписка").navigationBarTitleDisplayMode(.inline).toolbar(.visible, for: .navigationBar)
            .task { while !Task.isCancelled { await reload(); try? await Task.sleep(nanoseconds: 20_000_000_000) } }
    }
    private func reload() async { do { ticket = try await model.api.ticket(id: id); error = nil } catch { self.error = "Не удалось загрузить переписку." } }
}

private func duration(_ seconds: TimeInterval) -> String {
    let value = max(0, Int(seconds))
    return String(format: "%02d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
}
private func traffic(_ value: Int64?) -> String {
    guard let value else { return "Нет данных" }
    return ByteCountFormatter.string(fromByteCount: value, countStyle: .binary)
}
private func trafficLimit(_ value: Int64?) -> String {
    guard let value else { return "Лимит неизвестен" }
    return value == 0 ? "Безлимит" : traffic(value)
}
