import SwiftUI

private enum MenuTab: String, CaseIterable, Identifiable {
    case usage
    case services
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .usage: "Usage"
        case .services: "Services"
        case .settings: "Settings"
        }
    }
}

/// Shared sizing and typography across all usage meter cards so every card,
/// bar, title, subtitle, percent/pace stack, and caption is uniform.
private enum MeterCardStyle {
    static let cardSpacing: CGFloat = 6
    static let panelHorizontalPadding: CGFloat = 12
    static let panelVerticalPadding: CGFloat = 9
    static let meterGroupSpacing: CGFloat = 7
    static let meterElementSpacing: CGFloat = 3
    static let barHeight: CGFloat = 8
}

struct UsageMenuView: View {
    @Bindable var quotas: QuotaMonitor
    @Bindable var services: AIServiceSelectionStore
    @Bindable var launchAtLogin: LaunchAtLoginManager
    @Bindable var appearance: AppearancePreferenceStore
    @Bindable var notifier: QuotaAlertNotifier
    @Bindable var grokSource: GrokSignInSourceStore
    @Bindable var updates: AppUpdateChecker
    var onShowGuide: () -> Void
    var onShowUpdate: () -> Void
    var onLayout: () -> Void = {}

    @State private var tab: MenuTab = .usage
    @State private var expandedService: AIService?
    @State private var copiedService: AIService?
    @State private var geminiAppAccountIndex: String = GeminiAppSettings.accountIndex()
    @State private var geminiAppCookieDraft = ""
    @State private var hasManualGeminiAppCookie: Bool = GeminiAppSettings.hasManualCookie()
    @State private var hasGeminiAppWebSession: Bool = GeminiAppSettings.hasWebSession()
    private let timeZoneOptions = TimeZonePreference.allOptions()

    private var scale: Double { appearance.interfaceScale }
    private var timeZone: TimeZone { appearance.resolvedTimeZone }

    private func points(_ original: CGFloat) -> CGFloat {
        MenuMetrics.points(original, scale: scale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: points(10)) {
            header
            if let notice = updates.notice {
                updateBanner(notice)
            }
            Picker("Section", selection: $tab) {
                ForEach(MenuTab.allCases) { page in
                    Text(page.title).tag(page)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .font(MenuMetrics.font(13, scale: scale, weight: .semibold))
            .accessibilityLabel("Section")

            switch tab {
            case .usage:
                usageSection
            case .services:
                servicesSection
            case .settings:
                settings
            }
        }
        .padding(points(12))
        .frame(width: MenuMetrics.width(for: scale))
        .liquidGlassBackground(menuShell: true, scheme: appearance.resolvedScheme)
        .environment(\.menuScale, scale)
        .task {
            await notifier.refreshAuthorizationStatus()
        }
        .onChange(of: tab) { _, _ in onLayout() }
        .onChange(of: expandedService) { _, _ in onLayout() }
        .onChange(of: services.enabledServices) { _, _ in onLayout() }
        .onChange(of: appearance.interfaceScale) { _, _ in onLayout() }
        .onChange(of: appearance.timeZoneIdentifier) { _, _ in onLayout() }
        .onChange(of: updates.notice) { _, _ in onLayout() }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: points(2)) {
                Text("AI Usage Meter")
                    .font(MenuMetrics.font(19, scale: scale, weight: .semibold))
                    .foregroundStyle(LiquidGlass.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(updatedLabel)
                    .font(MenuMetrics.font(12, scale: scale))
                    .foregroundStyle(LiquidGlass.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: points(8))
            if quotas.isRefreshing {
                ProgressView()
                    .controlSize(.small)
            }
            Button("Refresh") {
                Task { await quotas.refresh(userInitiated: true) }
            }
            .glassPlainButton(compact: true)
            .keyboardShortcut("r")
            .disabled(quotas.isRefreshing)
            .accessibilityHint("Reads usage for your enabled AI services")
            Button("Quit") {
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q")
            .glassPlainButton(compact: true)
        }
    }

    // MARK: - Usage Tab (Dynamic Cards)

    private var usageSection: some View {
        VStack(alignment: .leading, spacing: points(MeterCardStyle.cardSpacing)) {
            if services.enabledServices.isEmpty {
                emptyServicesCard
            } else {
                if services.isEnabled(.grok) || services.isEnabled(.cursor) {
                    GrokCursorCard(
                        bars: quotas.bars,
                        poolShares: quotas.poolShares,
                        grokEnabled: services.isEnabled(.grok),
                        cursorEnabled: services.isEnabled(.cursor),
                        scale: scale,
                        isRefreshing: quotas.isRefreshing,
                        timeZone: timeZone,
                        onConnect: { target in
                            openConnectGuide(for: target)
                        }
                    )
                }

                if services.isEnabled(.claude) {
                    PlanUsageCard(
                        title: quotas.claudeCardTitle,
                        windows: quotas.claudeWindows,
                        scale: scale,
                        timeZone: timeZone,
                        connectLabel: "Connect Claude",
                        onConnect: { openConnectGuide(for: .claude) }
                    )
                }

                if services.isEnabled(.gemini) {
                    let sections = GeminiUsageParsing.cardSections(from: quotas.geminiWindows)
                    if sections.isEmpty {
                        PlanUsageCard(
                            title: GeminiUsageCopy.cardTitle,
                            windows: GeminiUsageParsing.loadingWindows(),
                            scale: scale,
                            timeZone: timeZone,
                            connectLabel: "Connect Antigravity",
                            onConnect: { openConnectGuide(for: .gemini) }
                        )
                    } else {
                        ForEach(sections) { section in
                            PlanUsageCard(
                                title: section.title,
                                windows: section.windows,
                                scale: scale,
                                timeZone: timeZone,
                                connectLabel: section.id == "google-gemini" ? "Connect Antigravity" : nil,
                                onConnect: { openConnectGuide(for: .gemini) }
                            )
                        }
                    }
                }

                if services.isEnabled(.geminiApp) {
                    PlanUsageCard(
                        title: quotas.geminiAppCardTitle,
                        windows: quotas.geminiAppWindows,
                        scale: scale,
                        timeZone: timeZone,
                        connectLabel: "Connect Gemini App",
                        onConnect: { openConnectGuide(for: .geminiApp) }
                    )
                }

                if services.isEnabled(.openai) {
                    PlanUsageCard(
                        title: quotas.openaiCardTitle,
                        windows: quotas.openaiWindows,
                        scale: scale,
                        timeZone: timeZone,
                        connectLabel: "Connect ChatGPT / Codex",
                        onConnect: { openConnectGuide(for: .openai) }
                    )
                }

                if services.isEnabled(.copilot) {
                    PlanUsageCard(
                        title: quotas.copilotCardTitle,
                        windows: quotas.copilotWindows,
                        scale: scale,
                        timeZone: timeZone,
                        connectLabel: "Connect GitHub Copilot",
                        onConnect: { openConnectGuide(for: .copilot) }
                    )
                }

                HStack {
                    Button {
                        tab = .services
                    } label: {
                        Label("Manage Services", systemImage: "slider.horizontal.3")
                            .font(MenuMetrics.font(12, scale: scale, weight: .medium))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(LiquidGlass.accent)
                    Spacer()
                    Text("\(services.enabledServices.count) active")
                        .font(MenuMetrics.font(11.5, scale: scale))
                        .foregroundStyle(LiquidGlass.textSecondary)
                }
                .padding(.top, points(2))
            }
        }
    }

    private var emptyServicesCard: some View {
        GlassPanel(
            padding: points(MeterCardStyle.panelHorizontalPadding),
            verticalPadding: points(12)
        ) {
            VStack(alignment: .leading, spacing: points(10)) {
                Text("Choose Your AI Services")
                    .font(MenuMetrics.font(16, scale: scale, weight: .semibold))
                    .foregroundStyle(LiquidGlass.textPrimary)
                Text("Pick the subscriptions you use. Only the services you turn on will appear here.")
                    .font(MenuMetrics.font(12.5, scale: scale))
                    .foregroundStyle(LiquidGlass.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: points(6)) {
                    ForEach(AIService.allCases) { service in
                        HStack(spacing: points(8)) {
                            Image(systemName: service.symbolName)
                                .font(MenuMetrics.font(13, scale: scale))
                                .foregroundStyle(LiquidGlass.accent)
                                .frame(width: points(18))
                            Text(service.displayName)
                                .font(MenuMetrics.font(13.5, scale: scale, weight: .medium))
                                .foregroundStyle(LiquidGlass.textPrimary)
                            Spacer()
                            Button("Add") {
                                enableAndGuide(service)
                            }
                            .glassPlainButton(compact: true)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Services Tab (Dynamic Picker + Connect Tools)

    private var servicesSection: some View {
        VStack(alignment: .leading, spacing: points(6)) {
            Text("Turn on the AI subscriptions you use. Click any service for quick connection tools.")
                .font(MenuMetrics.font(12, scale: scale))
                .foregroundStyle(LiquidGlass.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, points(2))

            ForEach(AIService.allCases) { service in
                serviceRow(service)
            }
        }
    }

    private func serviceRow(_ service: AIService) -> some View {
        let isEnabled = services.isEnabled(service)
        let isExpanded = expandedService == service
        let status = connectionStatus(for: service)

        return GlassPanel(
            padding: points(11),
            verticalPadding: points(8)
        ) {
            VStack(alignment: .leading, spacing: points(8)) {
                HStack(alignment: .center, spacing: points(8)) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            expandedService = isExpanded ? nil : service
                        }
                    } label: {
                        HStack(spacing: points(8)) {
                            Image(systemName: service.symbolName)
                                .font(MenuMetrics.font(14, scale: scale, weight: .semibold))
                                .foregroundStyle(isEnabled ? LiquidGlass.accent : LiquidGlass.textSecondary)
                                .frame(width: points(18))
                            VStack(alignment: .leading, spacing: points(1)) {
                                HStack(spacing: points(6)) {
                                    Text(service.displayName)
                                        .font(MenuMetrics.font(14, scale: scale, weight: .semibold))
                                        .foregroundStyle(LiquidGlass.textPrimary)
                                        .lineLimit(1)
                                    statusPill(status)
                                }
                                Text(service.tagline)
                                    .font(MenuMetrics.font(11.5, scale: scale))
                                    .foregroundStyle(LiquidGlass.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            Spacer(minLength: points(4))
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(MenuMetrics.font(10.5, scale: scale, weight: .semibold))
                                .foregroundStyle(LiquidGlass.textSecondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Toggle("", isOn: Binding(
                        get: { services.isEnabled(service) },
                        set: { newValue in
                            services.setEnabled(service, newValue)
                            quotas.handleServiceSelectionChanged()
                            if newValue, status != .connected {
                                expandedService = service
                            }
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .accessibilityLabel("Enable \(service.displayName)")
                }

                if isExpanded {
                    Divider()
                        .opacity(0.35)
                    connectGuide(for: service)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func connectGuide(for service: AIService) -> some View {
        let appInstalled = AIServiceDetection.installedAppURL(for: service) != nil
        return VStack(alignment: .leading, spacing: points(7)) {
            Text(service.connectSummary)
                .font(MenuMetrics.font(12, scale: scale))
                .foregroundStyle(LiquidGlass.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: points(6)) {
                if service == .geminiApp {
                    Button(hasGeminiAppWebSession ? "Re-sign in" : "Sign in") {
                        GeminiAppWebSession.shared.presentSignInWindow {
                            hasGeminiAppWebSession = GeminiAppSettings.hasWebSession()
                            if !services.isEnabled(.geminiApp) {
                                services.setEnabled(.geminiApp, true)
                                quotas.handleServiceSelectionChanged()
                            } else {
                                Task { await quotas.refresh(userInitiated: true) }
                            }
                        }
                    }
                    .glassProminentButton(compact: true)
                    if hasGeminiAppWebSession {
                        Button("Sign Out") {
                            Task {
                                await GeminiAppWebSession.shared.signOut()
                                hasGeminiAppWebSession = false
                                if services.isEnabled(.geminiApp) {
                                    await quotas.refresh(userInitiated: true)
                                }
                            }
                        }
                        .glassPlainButton(compact: true)
                    }
                    Button("Open in Browser") {
                        ServiceConnectHelper.openInstallPage(for: service)
                    }
                    .glassPlainButton(compact: true)
                    if appInstalled {
                        Button("Open App") {
                            ServiceConnectHelper.openApp(for: service)
                        }
                        .glassPlainButton(compact: true)
                    }
                } else if appInstalled {
                    Button("Open App") {
                        ServiceConnectHelper.openApp(for: service)
                    }
                    .glassProminentButton(compact: true)
                } else {
                    Button(service.installButtonTitle) {
                        ServiceConnectHelper.openInstallPage(for: service)
                    }
                    .glassPlainButton(compact: true)
                }

                if let command = service.terminalCommand {
                    Button("Run `\(command)`") {
                        ServiceConnectHelper.runInTerminal(command)
                    }
                    .glassPlainButton(compact: true)

                    Button(copiedService == service ? "Copied" : "Copy") {
                        ServiceConnectHelper.copyCommand(command)
                        copiedService = service
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2))
                            if copiedService == service {
                                copiedService = nil
                            }
                        }
                    }
                    .glassPlainButton(compact: true)
                }
            }

            if service == .geminiApp {
                VStack(alignment: .leading, spacing: points(6)) {
                    HStack(spacing: points(6)) {
                        Text("Account")
                            .font(MenuMetrics.font(11.5, scale: scale, weight: .semibold))
                            .foregroundStyle(LiquidGlass.textSecondary)
                        Picker("Account", selection: $geminiAppAccountIndex) {
                            Text("Automatic").tag("")
                            ForEach(0..<10, id: \.self) { index in
                                Text("/u/\(index)").tag("\(index)")
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.mini)
                        .onChange(of: geminiAppAccountIndex) { _, newValue in
                            GeminiAppSettings.setAccountIndex(newValue)
                            if services.isEnabled(.geminiApp) {
                                Task { await quotas.refresh(userInitiated: true) }
                            }
                        }
                    }

                    HStack(spacing: points(6)) {
                        SecureField("Paste Cookie header (optional)", text: $geminiAppCookieDraft)
                            .textFieldStyle(.plain)
                            .font(MenuMetrics.font(12, scale: scale))
                            .padding(.horizontal, points(8))
                            .padding(.vertical, points(5))
                            .background {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(.quaternary)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(.tertiary, lineWidth: 0.8)
                                    }
                            }
                            .onSubmit { saveGeminiAppCookie() }

                        Button("Save") {
                            saveGeminiAppCookie()
                        }
                        .font(MenuMetrics.font(12, scale: scale, weight: .semibold))
                        .foregroundStyle(LiquidGlass.accent)
                        .buttonStyle(.borderless)
                        .disabled(geminiAppCookieDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        if hasManualGeminiAppCookie {
                            Button("Clear") {
                                GeminiAppSettings.clearManualCookieHeader()
                                hasManualGeminiAppCookie = false
                                if services.isEnabled(.geminiApp) {
                                    Task { await quotas.refresh(userInitiated: true) }
                                }
                            }
                            .font(MenuMetrics.font(12, scale: scale))
                            .foregroundStyle(LiquidGlass.textSecondary)
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }

            HStack(spacing: points(10)) {
                if service == .grok || service == .geminiApp {
                    Button(service == .grok ? "Full Disk Access (Grok.app)" : "Allow AI Usage Meter in Full Disk Access") {
                        Self.openFullDiskAccessSettings()
                    }
                    .font(MenuMetrics.font(12, scale: scale))
                    .buttonStyle(.borderless)
                    .foregroundStyle(LiquidGlass.accent)
                }
                Spacer()
                Button("Check Connection") {
                    if !services.isEnabled(service) {
                        services.setEnabled(service, true)
                        quotas.handleServiceSelectionChanged()
                    } else {
                        Task { await quotas.refresh(userInitiated: true) }
                    }
                }
                .font(MenuMetrics.font(12, scale: scale, weight: .semibold))
                .buttonStyle(.borderless)
                .foregroundStyle(LiquidGlass.accent)
            }
        }
    }

    private func saveGeminiAppCookie() {
        let saved = GeminiAppSettings.saveManualCookieHeader(geminiAppCookieDraft)
        hasManualGeminiAppCookie = GeminiAppSettings.hasManualCookie()
        if saved {
            geminiAppCookieDraft = ""
            if !services.isEnabled(.geminiApp) {
                services.setEnabled(.geminiApp, true)
                quotas.handleServiceSelectionChanged()
            } else {
                Task { await quotas.refresh(userInitiated: true) }
            }
        }
    }

    private func connectionStatus(for service: AIService) -> ServiceConnectionState {
        quotas.serviceConnectionState(
            for: service,
            isEnabled: services.isEnabled(service),
            localState: AIServiceDetection.localState(for: service)
        )
    }

    private func statusPill(_ state: ServiceConnectionState) -> some View {
        let (label, color): (String, Color) = switch state {
        case .connected: ("Connected", Color(nsColor: .systemGreen))
        case .needsSignIn: ("Sign in", Color(nsColor: .systemOrange))
        case .notInstalled: ("Setup", LiquidGlass.textSecondary)
        }
        return HStack(spacing: points(3)) {
            Circle()
                .fill(color)
                .frame(width: points(6), height: points(6))
            Text(label)
                .font(MenuMetrics.font(10.5, scale: scale, weight: .medium))
                .foregroundStyle(color)
        }
    }

    private func openConnectGuide(for service: AIService) {
        expandedService = service
        tab = .services
    }

    private func enableAndGuide(_ service: AIService) {
        services.setEnabled(service, true)
        quotas.handleServiceSelectionChanged()
        if connectionStatus(for: service) != .connected {
            expandedService = service
            tab = .services
        }
    }

    // MARK: - Settings Tab

    private var settings: some View {
        GlassPanel(padding: points(14)) {
            VStack(alignment: .leading, spacing: points(14)) {
                VStack(alignment: .leading, spacing: points(6)) {
                    HStack {
                        Text("Text Size")
                            .font(MenuMetrics.font(15, scale: scale, weight: .semibold))
                            .foregroundStyle(LiquidGlass.textPrimary)
                        Spacer()
                        Text("\(sizePercent)%")
                            .font(MenuMetrics.font(13, scale: scale, weight: .semibold, monospaced: true))
                            .foregroundStyle(LiquidGlass.textSecondary)
                            .accessibilityHidden(true)
                        if abs(scale - MenuMetrics.defaultScale) > 0.001 {
                            Button("Reset") {
                                appearance.interfaceScale = MenuMetrics.defaultScale
                            }
                            .font(MenuMetrics.font(13, scale: scale))
                            .buttonStyle(.borderless)
                            .accessibilityHint("Returns text to the default size")
                        }
                    }
                    Slider(
                        value: sizePercentBinding,
                        in: MenuMetrics.minimumPercent...MenuMetrics.maximumPercent,
                        step: MenuMetrics.percentStep
                    ) {
                        Text("Text Size")
                    } minimumValueLabel: {
                        Image(systemName: "textformat.size.smaller")
                            .accessibilityHidden(true)
                    } maximumValueLabel: {
                        Image(systemName: "textformat.size.larger")
                            .accessibilityHidden(true)
                    }
                    .labelsHidden()
                    .accessibilityValue("\(sizePercent) percent")
                    Text("Scales the text and the whole menu.")
                        .font(MenuMetrics.font(12, scale: scale))
                        .foregroundStyle(LiquidGlass.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: points(6)) {
                    Text("Appearance")
                        .font(MenuMetrics.font(15, scale: scale, weight: .semibold))
                        .foregroundStyle(LiquidGlass.textPrimary)
                    AppearancePicker(preference: $appearance.preference)
                    Text("System follows this Mac. Light or Dark keeps the menu that way.")
                        .font(MenuMetrics.font(12, scale: scale))
                        .foregroundStyle(LiquidGlass.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: points(6)) {
                    HStack {
                        Text("Time Zone")
                            .font(MenuMetrics.font(15, scale: scale, weight: .semibold))
                            .foregroundStyle(LiquidGlass.textPrimary)
                        Spacer()
                        if appearance.isCustomTimeZone {
                            Button("Reset") {
                                appearance.timeZoneIdentifier = TimeZonePreference.systemSelection
                            }
                            .font(MenuMetrics.font(13, scale: scale))
                            .buttonStyle(.borderless)
                            .accessibilityHint("Returns time zone to this Mac's system setting")
                        }
                    }
                    Picker("Time Zone", selection: $appearance.timeZoneIdentifier) {
                        Text(TimeZonePreference.systemLabel())
                            .tag(TimeZonePreference.systemSelection)
                        Divider()
                        ForEach(timeZoneOptions) { option in
                            Text(option.displayName).tag(option.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .font(MenuMetrics.font(13, scale: scale))
                    .accessibilityLabel("Time Zone")
                    Text("All reset times and daily alerts use \(TimeZonePreference.readableIdentifier(timeZone.identifier)) · \(TimeZonePreference.currentTimePreview(for: timeZone)).")
                        .font(MenuMetrics.font(12, scale: scale))
                        .foregroundStyle(LiquidGlass.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if services.isEnabled(.grok) {
                    VStack(alignment: .leading, spacing: points(6)) {
                        Text("Grok Sign-In")
                            .font(MenuMetrics.font(15, scale: scale, weight: .semibold))
                            .foregroundStyle(LiquidGlass.textPrimary)
                        Picker("Grok Sign-In", selection: $grokSource.source) {
                            ForEach(GrokSignInSource.allCases) { source in
                                Text(source.title).tag(source)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .font(MenuMetrics.font(13, scale: scale))
                        Text(grokSourceHint)
                            .font(MenuMetrics.font(12, scale: scale))
                            .foregroundStyle(LiquidGlass.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if grokSource.source.usesGrokApp {
                            Button("Open Full Disk Access Settings") {
                                Self.openFullDiskAccessSettings()
                            }
                            .font(MenuMetrics.font(13, scale: scale))
                            .buttonStyle(.borderless)
                        }
                    }
                    .onChange(of: grokSource.source) { _, _ in
                        Task { await quotas.refresh() }
                    }
                }

                Toggle("Open at Login", isOn: launchAtLoginBinding)
                    .font(MenuMetrics.font(15, scale: scale))
                VStack(alignment: .leading, spacing: points(8)) {
                    Toggle("Spike Alerts", isOn: $notifier.alertsEnabled)
                        .font(MenuMetrics.font(15, scale: scale))
                        .onChange(of: notifier.alertsEnabled) { _, enabled in
                            guard enabled else { return }
                            Task { await notifier.requestAuthorizationIfNeeded() }
                        }
                    if notifier.alertsEnabled {
                        Picker("Notify", selection: $notifier.repeatMode) {
                            ForEach(SpikeAlertRepeat.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .font(MenuMetrics.font(13, scale: scale))
                        .accessibilityLabel("Notify")
                        VStack(alignment: .leading, spacing: points(6)) {
                            HStack {
                                Text("Amount")
                                    .font(MenuMetrics.font(15, scale: scale, weight: .semibold))
                                    .foregroundStyle(LiquidGlass.textPrimary)
                                Spacer()
                                Text("\(notifier.stepPercent)%")
                                    .font(MenuMetrics.font(13, scale: scale, weight: .semibold, monospaced: true))
                                    .foregroundStyle(LiquidGlass.textSecondary)
                                    .accessibilityHidden(true)
                            }
                            Slider(
                                value: stepPercentBinding,
                                in: Double(QuotaBurnEvaluator.minimumPercent)...Double(QuotaBurnEvaluator.maximumPercent),
                                step: Double(QuotaBurnEvaluator.percentStep)
                            ) {
                                Text("Amount")
                            } minimumValueLabel: {
                                Text("\(QuotaBurnEvaluator.minimumPercent)%")
                                    .font(MenuMetrics.font(11.5, scale: scale))
                                    .foregroundStyle(LiquidGlass.textSecondary)
                            } maximumValueLabel: {
                                Text("\(QuotaBurnEvaluator.maximumPercent)%")
                                    .font(MenuMetrics.font(11.5, scale: scale))
                                    .foregroundStyle(LiquidGlass.textSecondary)
                            }
                            .labelsHidden()
                            .accessibilityValue("\(notifier.stepPercent) percent")
                        }
                        Text(notifier.spikeHint)
                            .font(MenuMetrics.font(12, scale: scale))
                            .foregroundStyle(LiquidGlass.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if notifier.authorization == .denied {
                    Button("Open Notification Settings") {
                        QuotaAlertNotifier.openNotificationSettings()
                    }
                    .font(MenuMetrics.font(13, scale: scale))
                    .buttonStyle(.borderless)
                }
                Text("Reads only local sign-ins for the AI services you turn on. No server, no analytics. Latest numbers sync through your iCloud for the iPhone viewer.")
                    .font(MenuMetrics.font(12, scale: scale))
                    .foregroundStyle(LiquidGlass.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Guide", action: onShowGuide)
                        .glassPlainButton(compact: true)
                    Spacer(minLength: points(8))
                    SendFeedbackButton()
                        .glassPlainButton(compact: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func updateBanner(_ notice: AppUpdateNotice) -> some View {
        HStack(alignment: .center, spacing: points(8)) {
            VStack(alignment: .leading, spacing: points(2)) {
                Text("Update available")
                    .font(MenuMetrics.font(13.5, scale: scale, weight: .semibold))
                    .foregroundStyle(LiquidGlass.textPrimary)
                Text("\(notice.versionLabel) is ready.")
                    .font(MenuMetrics.font(12, scale: scale))
                    .foregroundStyle(LiquidGlass.textSecondary)
            }
            Spacer(minLength: points(8))
            Button("Update", action: onShowUpdate)
                .glassPlainButton(compact: true)
                .accessibilityHint("Shows what’s new and where to download it")
        }
    }

    private var grokSourceHint: String {
        switch grokSource.source {
        case .cli:
            "Uses the grok CLI login (run grok login in Terminal). No extra permissions."
        case .cliAndGrokApp:
            "Falls back to Grok.app’s sign-in when the CLI has none. Needs Full Disk Access."
        }
    }

    private static func openFullDiskAccessSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
        NSWorkspace.shared.open(url)
    }

    private var sizePercent: Int {
        Int(MenuMetrics.percent(for: scale).rounded())
    }

    private var stepPercentBinding: Binding<Double> {
        Binding(
            get: { Double(notifier.stepPercent) },
            set: { notifier.stepPercent = Int($0.rounded()) }
        )
    }

    private var sizePercentBinding: Binding<Double> {
        Binding(
            get: { MenuMetrics.percent(for: appearance.interfaceScale) },
            set: { appearance.interfaceScale = MenuMetrics.scale(forPercent: $0) }
        )
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { launchAtLogin.isEnabled },
            set: { launchAtLogin.setEnabled($0) }
        )
    }

    private var updatedLabel: String {
        if quotas.isRefreshing, quotas.lastUpdated == nil {
            return "Reading usage…"
        }
        guard let date = quotas.lastUpdated else { return "Waiting for the first read" }
        if Date.now.timeIntervalSince(date) < 5 {
            return "Updated just now"
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return "Updated \(formatter.localizedString(for: date, relativeTo: .now))"
    }
}

// MARK: - Grok / Cursor / Grok Ultra Card (Uniform MeterCardStyle)

private struct GrokCursorCard: View {
    var bars: [QuotaBar]
    var poolShares: [QuotaParsing.PoolShare]
    var grokEnabled: Bool
    var cursorEnabled: Bool
    var scale: Double
    var isRefreshing: Bool
    var timeZone: TimeZone = .current
    var now: Date = .now
    var onConnect: (AIService) -> Void

    private static let segmentOrder: [QuotaKind] = [.grokBot, .cursorModels, .otherModels]

    private func points(_ original: CGFloat) -> CGFloat {
        MenuMetrics.points(original, scale: scale)
    }

    private var activeKinds: [QuotaKind] {
        var kinds: [QuotaKind] = []
        if cursorEnabled {
            kinds.append(contentsOf: [.grokBot, .cursorModels, .otherModels])
        }
        if grokEnabled {
            kinds.append(.superGrok)
        }
        return kinds
    }

    private var cardTitle: String {
        SubscriptionPlanName.dynamicGrokCursorTitle(
            readyTitles: readySamples.map { ($0.kind, $0.bar.title) },
            grokEnabled: grokEnabled,
            cursorEnabled: cursorEnabled
        )
    }

    private var readySamples: [(kind: QuotaKind, bar: QuotaBar)] {
        activeKinds.compactMap { kind in
            guard let bar = bars.first(where: { $0.kind == kind }), bar.state == .ready else {
                return nil
            }
            return (kind, bar)
        }
    }

    private var combined: (usedPercent: Double, pace: QuotaPace?)? {
        QuotaParsing.combinedAllowance(
            readySamples.map {
                QuotaParsing.AllowanceSample(
                    usedPercent: $0.bar.usedPercent,
                    start: $0.bar.periodStart,
                    end: $0.bar.periodEnd
                )
            },
            now: now
        )
    }

    private var splitShares: [QuotaParsing.PoolShare]? {
        guard !poolShares.isEmpty else { return nil }
        let ordered = Self.segmentOrder.compactMap { kind in
            poolShares.first { $0.kind == kind }
        }
        guard ordered.count == poolShares.count,
              QuotaParsing.isAdditiveSplit(ordered.map(\.percent), totalPercent: combined?.usedPercent ?? -1)
        else { return nil }
        return ordered
    }

    private var drawnSegments: [SegmentedAllowanceBar.Segment] {
        if let shares = splitShares {
            let fractions = QuotaParsing.sharedPoolTrackFractions(
                totalPercent: combined?.usedPercent,
                shares: shares.map(\.percent)
            )
            return zip(shares, fractions).compactMap { share, fraction in
                guard fraction > 0 else { return nil }
                return SegmentedAllowanceBar.Segment(
                    id: share.kind.rawValue,
                    fraction: fraction,
                    color: segmentColor(share.kind)
                )
            }
        }
        return QuotaParsing.sharedPoolTrackFractions(totalPercent: combined?.usedPercent, shares: nil)
            .enumerated()
            .compactMap { index, fraction in
                guard fraction > 0 else { return nil }
                return SegmentedAllowanceBar.Segment(
                    id: "total-\(index)",
                    fraction: fraction,
                    color: usageFillColor(displayedPercent: displayedTotalPercent)
                )
            }
    }

    var body: some View {
        GlassPanel(
            padding: points(MeterCardStyle.panelHorizontalPadding),
            verticalPadding: points(MeterCardStyle.panelVerticalPadding)
        ) {
            VStack(alignment: .leading, spacing: points(MeterCardStyle.meterElementSpacing)) {
                HStack(alignment: .bottom, spacing: points(6)) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(cardTitle)
                            .font(MenuMetrics.font(17, scale: scale, weight: .semibold))
                            .foregroundStyle(LiquidGlass.textPrimary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .accessibilityAddTraits(.isHeader)
                        Text("Weekly")
                            .font(MenuMetrics.font(11.5, scale: scale, weight: .semibold))
                            .foregroundStyle(LiquidGlass.textPrimary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    Spacer(minLength: points(4))
                    VStack(alignment: .trailing, spacing: points(1)) {
                        Text(totalUsedText)
                            .font(MenuMetrics.font(14, scale: scale, weight: .semibold, monospaced: true))
                            .foregroundStyle(totalUsageColor)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        if let pace = combined?.pace {
                            Text(pace.text)
                                .font(MenuMetrics.font(14, scale: scale, weight: .semibold, monospaced: true))
                                .foregroundStyle(subscriptionPaceColor(pace))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(totalAccessibility)
                }

                if combined != nil {
                    SegmentedAllowanceBar(
                        segments: drawnSegments,
                        height: points(MeterCardStyle.barHeight)
                    )
                    .frame(maxWidth: .infinity)
                    .accessibilityHidden(true)
                } else if isRefreshing && bars.isEmpty {
                    Text("Checking \(cardTitle) usage…")
                        .font(MenuMetrics.font(11.5, scale: scale))
                        .foregroundStyle(LiquidGlass.textSecondary)
                }

                if let shares = splitShares {
                    legend(shares)
                }

                if !resetLines.isEmpty {
                    VStack(spacing: points(2)) {
                        ForEach(resetLines, id: \.self) { line in
                            Text(line)
                                .font(MenuMetrics.font(11, scale: scale))
                                .foregroundStyle(LiquidGlass.textPrimary)
                                .multilineTextAlignment(.center)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .accessibilityLabel(line)
                        }
                    }
                }

                if combined == nil, !unavailableNotes.isEmpty {
                    VStack(alignment: .leading, spacing: points(4)) {
                        ForEach(unavailableNotes, id: \.self) { note in
                            Text(note)
                                .font(MenuMetrics.font(11.5, scale: scale))
                                .foregroundStyle(LiquidGlass.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if combined == nil && !isRefreshing {
                    Button(grokEnabled && !cursorEnabled ? "Connect Grok" : "Connect \(cardTitle)") {
                        onConnect(grokEnabled && !cursorEnabled ? .grok : .cursor)
                    }
                    .font(MenuMetrics.font(12, scale: scale, weight: .semibold))
                    .buttonStyle(.borderless)
                    .foregroundStyle(LiquidGlass.accent)
                    .padding(.top, points(2))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
    }

    private var totalUsedText: String {
        guard combined != nil else { return "—" }
        return "\(displayedTotalPercent)% used"
    }

    private var displayedTotalPercent: Int {
        Int((combined?.usedPercent ?? 0).rounded())
    }

    private var totalUsageColor: Color {
        guard combined != nil else { return LiquidGlass.textPrimary }
        return usageFillColor(displayedPercent: displayedTotalPercent)
    }

    private var totalAccessibility: String {
        guard let combined else { return "\(cardTitle) unavailable" }
        if let pace = combined.pace {
            return "\(cardTitle), \(totalUsedText), \(pace.text)"
        }
        return "\(cardTitle), \(totalUsedText)"
    }

    private var sharedReset: Date? {
        let resets = readySamples.compactMap(\.bar.periodEnd)
        guard resets.count == readySamples.count,
              QuotaParsing.subscriptionResetsShareOneLine(resets, timeZone: timeZone) else {
            return nil
        }
        return resets.first
    }

    private var resetLines: [String] {
        if let reset = sharedReset {
            return [QuotaParsing.subscriptionResetLine(reset: reset, now: now, timeZone: timeZone)]
        }
        var lines: [String] = []
        for sample in readySamples {
            guard let reset = sample.bar.periodEnd else { continue }
            let line = QuotaParsing.subscriptionResetLine(reset: reset, now: now, timeZone: timeZone)
            if !lines.contains(line) {
                lines.append(line)
            }
        }
        return lines
    }

    private var unavailableNotes: [String] {
        var lines: [String] = []
        for kind in activeKinds {
            guard let bar = bars.first(where: { $0.kind == kind }),
                  bar.state != .ready,
                  !bar.isLoadingPlaceholder,
                  !bar.detail.isEmpty,
                  !lines.contains(bar.detail)
            else { continue }
            lines.append(bar.detail)
        }
        return lines
    }

    private func legend(_ shares: [QuotaParsing.PoolShare]) -> some View {
        HStack(alignment: .top, spacing: points(10)) {
            ForEach(shares) { share in
                VStack(alignment: .leading, spacing: points(2)) {
                    HStack(spacing: points(5)) {
                        Circle()
                            .fill(segmentColor(share.kind))
                            .frame(width: points(8), height: points(8))
                            .accessibilityHidden(true)
                        Text(legendTitle(share.kind))
                            .font(MenuMetrics.font(12, scale: scale, weight: .semibold))
                            .foregroundStyle(LiquidGlass.textPrimary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    Text("\(Int(share.percent.rounded()))% used")
                        .font(MenuMetrics.font(13, scale: scale, weight: .semibold, monospaced: true))
                        .foregroundStyle(
                            usageLevelColor(
                                displayedPercent: Int(share.percent.rounded()),
                                unchanged: segmentColor(share.kind)
                            )
                        )
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func legendTitle(_ kind: QuotaKind) -> String {
        switch kind {
        case .grokBot: return "Grok Bot"
        case .cursorModels: return "Grok Build"
        case .otherModels: return "Other"
        default: return kind.title
        }
    }

    private func segmentColor(_ kind: QuotaKind) -> Color {
        switch kind {
        case .grokBot: return Color(nsColor: .systemBlue)
        case .cursorModels: return Color(nsColor: .systemYellow)
        case .otherModels: return Color(nsColor: .systemRed)
        default: return Color(nsColor: .systemGray)
        }
    }
}

// MARK: - Multi-Window Plan Card (Claude, Google Gemini, Claude & GPT, ChatGPT, Copilot)

private struct PlanUsageCard<Window: PlanWindowReading>: View {
    let title: String
    let windows: [Window]
    let scale: Double
    var timeZone: TimeZone = .current
    var connectLabel: String? = nil
    var onConnect: (() -> Void)? = nil

    private func points(_ original: CGFloat) -> CGFloat {
        MenuMetrics.points(original, scale: scale)
    }

    private var hasAnyCurrentWindow: Bool {
        let now = Date.now
        return windows.contains { $0.isCurrent(at: now) }
    }

    private var isLoadingOnly: Bool {
        !windows.isEmpty && windows.allSatisfy(\.isLoading)
    }

    var body: some View {
        GlassPanel(
            padding: points(MeterCardStyle.panelHorizontalPadding),
            verticalPadding: points(MeterCardStyle.panelVerticalPadding)
        ) {
            VStack(alignment: .leading, spacing: points(MeterCardStyle.meterGroupSpacing)) {
                if windows.isEmpty {
                    cardTitle
                }
                ForEach(Array(windows.enumerated()), id: \.element.id) { index, window in
                    meter(window, showsCardTitle: index == 0)
                }
                if !hasAnyCurrentWindow, !isLoadingOnly, let connectLabel, let onConnect {
                    Button(connectLabel, action: onConnect)
                        .font(MenuMetrics.font(12, scale: scale, weight: .semibold))
                        .buttonStyle(.borderless)
                        .foregroundStyle(LiquidGlass.accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
    }

    private var cardTitle: some View {
        Text(title)
            .font(MenuMetrics.font(17, scale: scale, weight: .semibold))
            .foregroundStyle(LiquidGlass.textPrimary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .accessibilityAddTraits(.isHeader)
    }

    private func meter(_ window: Window, showsCardTitle: Bool) -> some View {
        let now = Date.now
        let pace = window.pace(at: now)
        return VStack(alignment: .leading, spacing: points(MeterCardStyle.meterElementSpacing)) {
            HStack(alignment: .bottom, spacing: points(6)) {
                VStack(alignment: .leading, spacing: 0) {
                    if showsCardTitle {
                        cardTitle
                    }
                    Text(window.title)
                        .font(MenuMetrics.font(11.5, scale: scale, weight: .semibold))
                        .foregroundStyle(LiquidGlass.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: points(4))
                if window.isCurrent(at: now) {
                    VStack(alignment: .trailing, spacing: points(1)) {
                        Text(window.usedText)
                            .font(MenuMetrics.font(14, scale: scale, weight: .semibold, monospaced: true))
                            .foregroundStyle(usageFillColor(displayedPercent: window.displayedPercent))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        if let pace {
                            Text(pace.text)
                                .font(MenuMetrics.font(14, scale: scale, weight: .semibold, monospaced: true))
                                .foregroundStyle(subscriptionPaceColor(pace))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                    }
                }
            }

            if window.isCurrent(at: now) {
                SegmentedAllowanceBar(
                    segments: [
                        SegmentedAllowanceBar.Segment(
                            id: window.id,
                            fraction: window.fillFraction,
                            color: usageFillColor(displayedPercent: window.displayedPercent)
                        ),
                    ],
                    height: points(MeterCardStyle.barHeight)
                )
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
            } else {
                Text(window.hint(at: now))
                    .font(MenuMetrics.font(11, scale: scale))
                    .foregroundStyle(LiquidGlass.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let line = window.resetLine(at: now, timeZone: timeZone) {
                Text(line)
                    .font(MenuMetrics.font(11, scale: scale))
                    .foregroundStyle(LiquidGlass.textPrimary)
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(window, pace: pace, now: now))
    }

    private func accessibilityText(_ window: Window, pace: QuotaPace?, now: Date) -> String {
        if window.isLoading {
            return "\(title), \(window.title), loading"
        }
        guard window.isCurrent(at: now) else {
            return "\(title), \(window.title), \(window.hint(at: now))"
        }
        var parts = ["\(title), \(window.title), \(window.usedText)"]
        if let pace { parts.append(pace.text) }
        if let line = window.resetLine(at: now, timeZone: timeZone) { parts.append(line) }
        return parts.joined(separator: ", ")
    }
}

private struct SegmentedAllowanceBar: View {
    struct Segment: Identifiable {
        var id: String
        var fraction: Double
        var color: Color
    }

    var segments: [Segment]
    var height: CGFloat

    var body: some View {
        GeometryReader { geo in
            let drawn = segments.filter { $0.fraction > 0 }
            let widths = QuotaParsing.exactSegmentWidths(
                fractions: drawn.map(\.fraction),
                usable: Double(geo.size.width)
            )
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(LiquidGlass.textSecondary.opacity(0.25))
                HStack(spacing: 0) {
                    ForEach(Array(drawn.enumerated()), id: \.element.id) { index, segment in
                        Capsule()
                            .fill(segment.color)
                            .frame(width: widths.indices.contains(index) ? CGFloat(widths[index]) : 0)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .frame(height: height)
    }
}

private func subscriptionPaceColor(_ pace: QuotaPace) -> Color {
    switch pace.colorBand {
    case .green: return Color(nsColor: .systemGreen)
    case .yellow: return Color(nsColor: .systemYellow)
    case .red: return Color(nsColor: .systemRed)
    }
}

private func usageLevelColor(displayedPercent: Int, unchanged: Color) -> Color {
    switch UsageTextLevel.level(displayedPercent: displayedPercent) {
    case .unchanged: return unchanged
    case .yellow: return Color(nsColor: .systemYellow)
    case .red: return Color(nsColor: .systemRed)
    }
}

private func usageFillColor(displayedPercent: Int) -> Color {
    switch UsageFillLevel.level(displayedPercent: displayedPercent) {
    case .green: return Color(nsColor: .systemGreen)
    case .yellow: return Color(nsColor: .systemYellow)
    case .red: return Color(nsColor: .systemRed)
    }
}
