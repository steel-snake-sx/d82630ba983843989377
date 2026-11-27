import SwiftUI

struct XrayNetworkSettingsView: View {
    let session: URLSession
    @ObservedObject private var network = NetworkManager.shared
    @ObservedObject private var xray = XrayCoreService.shared
    @State private var showsDiagnostics = false

    var body: some View {
        UXSettingsPage("Сеть") {
            UXSettingsSection("DNS и маршрутизация") {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Режим DNS").font(.subheadline.weight(.semibold))
                    Picker("Выбрать режим DNS", selection: $network.settings.dnsMode) {
                        ForEach(NetworkDNSMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("ux-network-dns-mode")
                }
                .uxSettingInsets()
                UXRule()
                LabeledContent("Активный резолвер", value: network.activeDoHStatus).uxSettingInsets()
                UXRule()
                Toggle(isOn: $network.settings.preferIPv4) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("IPv4 для прямых соединений Xray")
                        Text("Применяется при следующем запуске ядра")
                            .font(.footnote).foregroundStyle(UXColor.muted)
                    }
                }.uxSettingInsets()
                UXRule()
                NavigationLink {
                    XraySettingsView(session: session)
                } label: {
                    UXRowLabel(title: XraySettingsView.title, subtitle: xray.settingsStatus,
                               icon: "arrow.triangle.branch", chevron: true)
                }
                .buttonStyle(.plain)
            }
            Text("DNS не меняет внешний IP.")
                .font(.footnote).foregroundStyle(UXColor.muted)
            diagnosticsSection
            UXSettingsSection("Расширенные") {
                Button("Сбросить кэш маршрутов", role: .destructive) {
                    network.resetRouteMemory()
                }
                .uxSettingInsets()
            }
        }
        .uxSubnavigation("Сеть", back: "Настройки")
        .onAppear {
            if network.diagnostics.isEmpty && !network.isProbing {
                Task { await network.runDiagnostics(session: session) }
            }
        }
    }

    private var diagnosticsSection: some View {
        UXSettingsSection("Диагностика источников") {
            Button {
                Task { await network.runDiagnostics(session: session) }
            } label: {
                HStack {
                    Text(network.isProbing ? "Проверка источников…" : "Проверить доступность источников")
                    Spacer()
                    if network.isProbing { ProgressView() }
                }
            }
            .disabled(network.isProbing)
            .uxSettingInsets()

            if !network.diagnostics.isEmpty {
                UXRule()
                let available = network.diagnostics.filter { $0.status == .ok }.count
                DisclosureGroup("Доступно: \(available) из \(network.diagnostics.count)", isExpanded: $showsDiagnostics) {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(network.diagnostics) { row in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.sourceName).font(.subheadline.weight(.medium))
                                Text("\(row.status.shortLabel) · \(row.latencyMs) мс")
                                    .font(.caption).monospacedDigit()
                                    .foregroundStyle(row.status == .ok ? UXColor.muted : .orange)
                                Text(row.host).font(.caption).foregroundStyle(UXColor.muted)
                                if !row.note.isEmpty {
                                    Text(row.note).font(.caption2).foregroundStyle(UXColor.muted)
                                }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(.top, 8)
                }
                .uxSettingInsets()
            }
        }
    }
}

private struct XraySettingsView: View {
    static let title = "Xray и маршрутизация"

    let session: URLSession
    @ObservedObject private var xray = XrayCoreService.shared
    @ObservedObject private var network = NetworkManager.shared
    @State private var inputText = ""
    @State private var isPerformingAction = false
    @State private var confirmClear = false

    private var isWorking: Bool { isPerformingAction || xray.isBusy }

    var body: some View {
        UXSettingsPage(Self.title) {
            connectionSection
            routingSection
            subscriptionSection
            serverSection
        }
        .uxSubnavigation(Self.title, back: "Сеть")
        .alert("Удалить подписку и серверы Xray?", isPresented: $confirmClear) {
            Button("Удалить", role: .destructive) {
                if !isWorking { xray.clearAllConfigurations() }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Xray будет остановлен. Сохранённая подписка и серверы будут удалены.")
        }
    }

    private var connectionSection: some View {
        UXSettingsSection("Подключение") {
            Toggle("Включить встроенный Xray", isOn: $xray.enabled)
                .disabled(isWorking)
                .uxSettingInsets()
            UXRule()
            VStack(alignment: .leading, spacing: 4) {
                if isWorking {
                    ProgressView("Xray выполняет операцию…")
                } else {
                    Text(xray.settingsStatus).font(.subheadline.weight(.semibold))
                    if xray.isRunning, let port = xray.activeHTTPPort {
                        Text("HTTP-прокси: 127.0.0.1:\(port)")
                    }
                    if xray.lastError != nil {
                        // Errors from the core or URLSession may contain a private subscription URL or key.
                        Text("Не удалось выполнить действие Xray. Проверьте настройки и доступность сервера.")
                            .foregroundStyle(.red)
                    }
                }
                if !xray.xrayVersionText.isEmpty {
                    Text("Версия ядра: \(xray.xrayVersionText)")
                }
            }
            .font(.footnote)
            .foregroundStyle(UXColor.muted)
            .uxSettingInsets()
            .accessibilityElement(children: .combine)
        }
    }

    private var routingSection: some View {
        UXSettingsSection("Маршрутизация") {
            VStack(alignment: .leading, spacing: 0) {
                Text("Профиль").font(.subheadline.weight(.semibold))
                Picker("Профиль маршрутизации", selection: $xray.routingMode) {
                    ForEach(XrayRoutingMode.allCases) { mode in
                        Text(mode.settingsTitle).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(minHeight: 44)
                .disabled(isWorking)
                Text("При запущенном Xray: \(xray.routingMode.settingsExplanation)")
                    .font(.footnote).foregroundStyle(UXColor.muted)
            }
            .uxSettingInsets()
            UXRule()
            NavigationLink {
                XrayRoutingRulesView()
            } label: {
                let count = network.manualRouting.activeRuleCount
                UXRowLabel(title: XrayRoutingRulesView.title,
                           subtitle: count == 0 ? "По умолчанию" : "Правил: \(count)", chevron: true)
            }
            .buttonStyle(.plain)
        }
    }

    private var subscriptionSection: some View {
        UXSettingsSection("Подписка и ключи") {
            HStack(spacing: 8) {
                SecretKeyField(placeholder: "Ссылка или ключ Xray", text: $inputText)
                    .keyboardType(.URL)
                    .privacySensitive()
                PasteButton(payloadType: String.self) { values in
                    if !values.isEmpty { inputText = values.joined(separator: "\n") }
                }
                .labelStyle(.iconOnly)
                .accessibilityLabel("Вставить ссылку или ключ")
                .frame(minWidth: 44, minHeight: 44)
            }
            .uxSettingInsets()
            Text("Подходит HTTPS-ссылка подписки, ключ или конфигурация Xray.")
                .font(.footnote)
                .foregroundStyle(UXColor.muted)
                .padding(.horizontal, 13)
                .padding(.bottom, 8)
            UXRule()
            Button("Загрузить и применить") {
                let submitted = inputText
                runAction {
                    await xray.importInput(submitted, session: session)
                    if xray.lastError == nil && inputText == submitted { inputText = "" }
                }
            }
            .disabled(isWorking || inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .uxSettingInsets()

            if !xray.subscriptionURL.isEmpty {
                UXRule()
                Button("Обновить подписку") {
                    runAction { await xray.refreshSubscription(session: session) }
                }
                .disabled(isWorking)
                .uxSettingInsets()
            }
        }
    }

    private var serverSection: some View {
        UXSettingsSection("Серверы") {
            if xray.nodes.isEmpty {
                Text("Серверов пока нет. Добавьте подписку или ключ.")
                    .foregroundStyle(UXColor.muted)
                    .uxSettingInsets()
            }
            if !xray.nodes.isEmpty {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(xray.nodes) { node in
                        serverRow(node)
                        UXRule()
                    }
                }
                Menu("Проверить задержку") {
                    Button("По TCP") { runAction { await xray.pingTCPNodes() } }
                    Button("Через Xray") { runAction { await xray.pingConnectNodes() } }
                    Button("По TCP и через Xray") { runAction { await xray.pingAllNodes() } }
                }
                .disabled(isWorking)
                .uxSettingInsets()
            }
            if !xray.nodes.isEmpty || !xray.subscriptionURL.isEmpty {
                UXRule()
                Button("Удалить подписку и серверы", role: .destructive) { confirmClear = true }
                    .disabled(isWorking)
                    .uxSettingInsets()
            }
        }
    }

    private func serverRow(_ node: XrayNode) -> some View {
        let isSelected = node.id == xray.selectedNode?.id
        return Button {
            guard !isWorking, !isSelected || !xray.isRunning else { return }
            xray.selectedNodeID = node.id
            if !xray.enabled { xray.enabled = true }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(node.name).font(.subheadline.weight(.semibold))
                    let details = node.specSummary.isEmpty ? node.host : node.specSummary
                    if !details.isEmpty {
                        Text(details).font(.footnote).foregroundStyle(UXColor.muted)
                    }
                    if let latency = node.tcpLatencyMs {
                        latencyLabel("TCP", milliseconds: latency, warningThreshold: 180)
                    }
                    if let latency = node.connectLatencyMs {
                        latencyLabel("Через Xray", milliseconds: latency, warningThreshold: 450)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(UXColor.accent)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 5)
            .uxSettingInsets()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint("Выбор сервера включает Xray")
        .disabled(isWorking)
    }

    private func latencyLabel(_ name: String, milliseconds: Int, warningThreshold: Int) -> some View {
        let message = milliseconds < 0 ? "\(name): недоступен" : "\(name): \(milliseconds) мс"
        let color: Color = milliseconds < 0 ? .red : milliseconds >= warningThreshold ? .orange : UXColor.muted
        return Text(message).font(.caption.monospacedDigit()).foregroundStyle(color)
    }

    private func runAction(_ action: @escaping @MainActor () async -> Void) {
        guard !isWorking else { return }
        isPerformingAction = true
        Task {
            defer { isPerformingAction = false }
            await action()
        }
    }
}

private extension XrayCoreService {
    var settingsStatus: String {
        if isBusy { return "Xray выполняет операцию…" }
        if isRunning { return "Ядро запущено" }
        if !enabled { return "Xray выключен" }
        if nodes.isEmpty { return "Добавьте подписку или ключ" }
        return "Ядро не запущено"
    }
}

private extension XrayRoutingMode {
    var settingsTitle: String {
        switch self {
        case .smart: "Автоматический"
        case .proxyBlockedAndCatalogs: "Выбранные сервисы"
        case .proxyAllExceptDirect: "Почти весь трафик"
        }
    }

    var settingsExplanation: String {
        switch self {
        case .smart:
            "каталоги и отдельные сервисы идут через прокси. При сбое прямого соединения запрос может повториться через Xray."
        case .proxyBlockedAndCatalogs:
            "каталоги и отдельные сервисы идут через прокси. Остальные запросы обычно идут напрямую."
        case .proxyAllExceptDirect:
            "большинство запросов приложения идут через прокси. Kodik и локальные адреса по умолчанию идут напрямую."
        }
    }
}

private struct XrayRoutingRulesView: View {
    static let title = "Ручная маршрутизация"

    @ObservedObject private var network = NetworkManager.shared
    @ObservedObject private var xray = XrayCoreService.shared
    @State private var domainInput = ""
    @State private var domainRoute: DomainRouteOverride = .proxy
    @State private var domainError: String?
    @State private var confirmReset = false

    var body: some View {
        UXSettingsPage(Self.title) {
            Text("«Авто» использует выбранный профиль. Без запущенного Xray запросы могут идти напрямую даже с правилом «Через Xray».")
                .font(.footnote).foregroundStyle(UXColor.muted)
            servicesSection
            domainsSection
            if network.manualRouting.activeRuleCount > 0 || !network.manualRouting.customRules.isEmpty {
                UXSettingsSection("Сброс правил") {
                    Button("Сбросить ручные правила", role: .destructive) { confirmReset = true }
                        .uxSettingInsets()
                }
            }
        }
        .disabled(xray.isBusy)
        .uxSubnavigation(Self.title, back: XraySettingsView.title)
        .alert("Сбросить ручные правила?", isPresented: $confirmReset) {
            Button("Сбросить", role: .destructive) {
                if !xray.isBusy { network.manualRouting = ManualRoutingSettings() }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Сервисы вернутся к режиму «Авто». Все правила для своих доменов будут удалены.")
        }
    }

    private var servicesSection: some View {
        UXSettingsSection("Сервисы и источники") {
            ForEach(ManualServiceRoute.builtIn) { service in
                if service.id != ManualServiceRoute.builtIn.first?.id { UXRule() }
                VStack(alignment: .leading, spacing: 4) {
                    Text(service.title).font(.subheadline.weight(.semibold))
                    Text(service.subtitle).font(.footnote).foregroundStyle(UXColor.muted)
                    Picker("Маршрут: \(service.title)", selection: serviceBinding(service.id)) {
                        ForEach(DomainRouteOverride.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(minHeight: 44)
                }
                .uxSettingInsets()
            }
        }
    }

    private var domainsSection: some View {
        UXSettingsSection("Свои домены") {
            TextField("Домен, например example.com", text: $domainInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .uxSettingInsets()
            UXRule()
            Picker("Направление", selection: $domainRoute) {
                Text(DomainRouteOverride.proxy.title).tag(DomainRouteOverride.proxy)
                Text(DomainRouteOverride.direct.title).tag(DomainRouteOverride.direct)
            }
            .pickerStyle(.menu)
            .uxSettingInsets()
            UXRule()
            Button("Добавить домен", action: addCustomDomain)
                .disabled(domainInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .uxSettingInsets()
            if let domainError {
                Text(domainError).font(.footnote).foregroundStyle(.red).uxSettingInsets()
            }
            ForEach(network.manualRouting.customRules) { rule in
                UXRule()
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(rule.domain).font(.subheadline.weight(.semibold))
                        Picker("Маршрут: \(rule.domain)", selection: customBinding(rule.id)) {
                            if rule.route == .auto {
                                Text(DomainRouteOverride.auto.title).tag(DomainRouteOverride.auto)
                            }
                            Text(DomainRouteOverride.proxy.title).tag(DomainRouteOverride.proxy)
                            Text(DomainRouteOverride.direct.title).tag(DomainRouteOverride.direct)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(minHeight: 44)
                    }
                    Spacer(minLength: 8)
                    Button(role: .destructive) {
                        network.manualRouting.customRules.removeAll { $0.id == rule.id }
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(.red)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Удалить правило для \(rule.domain)")
                }
                .uxSettingInsets()
            }
        }
    }

    private func serviceBinding(_ id: String) -> Binding<DomainRouteOverride> {
        Binding(
            get: { network.manualRouting.serviceOverrides[id] ?? .auto },
            set: { route in
                network.manualRouting.serviceOverrides[id] = route == .auto ? nil : route
            }
        )
    }

    private func customBinding(_ id: UUID) -> Binding<DomainRouteOverride> {
        Binding(
            get: { network.manualRouting.customRules.first { $0.id == id }?.route ?? .proxy },
            set: { route in
                guard let index = network.manualRouting.customRules.firstIndex(where: { $0.id == id }) else { return }
                network.manualRouting.customRules[index].route = route
            }
        )
    }

    private func addCustomDomain() {
        guard let domain = CustomDomainRule.normalizedDomain(from: domainInput) else {
            domainError = "Введите корректный домен, например example.com."
            return
        }
        if let index = network.manualRouting.customRules.firstIndex(where: { $0.domain == domain }) {
            network.manualRouting.customRules[index].route = domainRoute
        } else {
            network.manualRouting.customRules.append(CustomDomainRule(id: UUID(), domain: domain, route: domainRoute))
        }
        domainError = nil
        domainInput = ""
    }
}
