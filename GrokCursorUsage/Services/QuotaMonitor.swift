import Foundation
import Observation
#if os(macOS)
import AppKit
#endif

struct QuotaRefreshSources: Sendable {
    var periodUsage: @Sendable () async -> CursorDashboardResult
    var sandUsage: @Sendable () async -> SandUsageFetch
    var grokBilling: @Sendable () async -> GrokBillingFetch
    var hasGrokSession: @Sendable () -> Bool
    var claudeUsage: @Sendable () async -> ClaudeUsageFetch
    var claudeTimedOut: @Sendable () async -> String
    var geminiUsage: @Sendable () async -> GeminiUsageFetch
    var geminiAppUsage: @Sendable () async -> GeminiAppUsageFetch
    var geminiAppTimedOut: @Sendable () async -> String
    var openaiUsage: @Sendable () async -> OpenAIUsageFetch
    var copilotUsage: @Sendable () async -> CopilotUsageFetch

    init(
        periodUsage: @escaping @Sendable () async -> CursorDashboardResult,
        sandUsage: @escaping @Sendable () async -> SandUsageFetch,
        grokBilling: @escaping @Sendable () async -> GrokBillingFetch,
        hasGrokSession: @escaping @Sendable () -> Bool,
        claudeUsage: @escaping @Sendable () async -> ClaudeUsageFetch = {
            .unavailable(ClaudeUsageCopy.signIn)
        },
        claudeTimedOut: @escaping @Sendable () async -> String = {
            ClaudeUsageCopy.unreachable
        },
        geminiUsage: @escaping @Sendable () async -> GeminiUsageFetch = {
            .unavailable(GeminiUsageCopy.cliNotInstalled)
        },
        geminiAppUsage: @escaping @Sendable () async -> GeminiAppUsageFetch = {
            .unavailable(GeminiAppUsageCopy.signIn)
        },
        geminiAppTimedOut: @escaping @Sendable () async -> String = {
            GeminiAppUsageCopy.unreachable
        },
        openaiUsage: @escaping @Sendable () async -> OpenAIUsageFetch = {
            .unavailable(OpenAIUsageCopy.signIn)
        },
        copilotUsage: @escaping @Sendable () async -> CopilotUsageFetch = {
            .unavailable(CopilotUsageCopy.signIn)
        }
    ) {
        self.periodUsage = periodUsage
        self.sandUsage = sandUsage
        self.grokBilling = grokBilling
        self.hasGrokSession = hasGrokSession
        self.claudeUsage = claudeUsage
        self.claudeTimedOut = claudeTimedOut
        self.geminiUsage = geminiUsage
        self.geminiAppUsage = geminiAppUsage
        self.geminiAppTimedOut = geminiAppTimedOut
        self.openaiUsage = openaiUsage
        self.copilotUsage = copilotUsage
    }

    static let live = QuotaRefreshSources(
        periodUsage: { await CursorQuotaClient.fetchPeriodUsage() },
        sandUsage: { await CursorQuotaClient.fetchSandUsage() },
        grokBilling: { await GrokQuotaClient.fetchBilling() },
        hasGrokSession: { GrokQuotaClient.hasSignedInSession() },
        claudeUsage: { await ClaudeQuotaClient.fetchUsage() },
        claudeTimedOut: { await ClaudeQuotaClient.timedOutMessage() },
        geminiUsage: { await GeminiQuotaClient.fetchUsage() },
        geminiAppUsage: { await GeminiAppQuotaClient.fetchUsage() },
        geminiAppTimedOut: { await GeminiAppQuotaClient.timedOutMessage() },
        openaiUsage: { await OpenAIQuotaClient.fetchUsage() },
        copilotUsage: { await CopilotQuotaClient.fetchUsage() }
    )
}

enum QuotaFetchTimeout {
    enum Race<T: Sendable>: Sendable {
        case finished(T)
        case timedOut
    }

    static func race<T: Sendable>(
        timeout: Duration,
        work: @escaping @Sendable () async -> T
    ) async -> Race<T> {
        await withTaskGroup(of: Race<T>.self) { group in
            group.addTask {
                .finished(await work())
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return .timedOut
            }
            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first
        }
    }
}

@MainActor
@Observable
final class QuotaMonitor {
    private(set) var bars: [QuotaBar]
    /// Named shares of the one weekly pool. Empty when no source sent them.
    /// The card then draws one bar at the total and does not invent a split.
    private(set) var poolShares: [QuotaParsing.PoolShare] = []
    /// Claude 5-hour and weekly windows.
    private(set) var claudeWindows: [ClaudeWindowReading] = []
    private(set) var claudePlanTitle: String?
    var claudeCardTitle: String { claudePlanTitle ?? ClaudeUsageCopy.cardTitle }
    /// Antigravity 5-hour and weekly windows (Gemini, Claude & GPT).
    private(set) var geminiWindows: [GeminiWindowReading] = []
    /// Gemini App (gemini.google.com/usage) 5-hour and weekly windows.
    private(set) var geminiAppWindows: [ServiceWindowReading] = []
    private(set) var geminiAppPlanTitle: String?
    var geminiAppCardTitle: String { geminiAppPlanTitle ?? GeminiAppUsageCopy.cardTitle }
    /// OpenAI / ChatGPT Codex windows.
    private(set) var openaiWindows: [ServiceWindowReading] = []
    private(set) var openaiPlanTitle: String?
    var openaiCardTitle: String { openaiPlanTitle ?? OpenAIUsageCopy.cardTitle }
    /// GitHub Copilot monthly window.
    private(set) var copilotWindows: [ServiceWindowReading] = []
    private(set) var copilotPlanTitle: String?
    var copilotCardTitle: String { copilotPlanTitle ?? CopilotUsageCopy.cardTitle }

    private(set) var lastUpdated: Date?
    private(set) var isRefreshing = false
    /// Pool the menu bar names: the one whose percent rose most recently.
    private(set) var menuBarKind: QuotaKind?

    var enabledServices: Set<AIService> {
        services?.enabledServices ?? [.grok, .cursor]
    }

    /// How often a running app polls in the background (5 minutes avoids API rate limits).
    static let refreshInterval: TimeInterval = 300

    private let defaults: UserDefaults
    private let notifier: QuotaAlertNotifier
    private let sources: QuotaRefreshSources
    private let services: AIServiceSelectionStore?
    private let fetchTimeout: Duration
    private var timer: Timer?
    private var windowResetRefresh: Task<Void, Never>?
    #if os(macOS)
    private var wakeObserver: (any NSObjectProtocol)?
    private var wakeRefreshTask: Task<Void, Never>?
    #endif
    private var menuBarFocus: QuotaMenuBarFocus

    init(
        defaults: UserDefaults = .standard,
        notifier: QuotaAlertNotifier,
        sources: QuotaRefreshSources = .live,
        services: AIServiceSelectionStore? = nil,
        fetchTimeout: Duration = .seconds(30)
    ) {
        self.defaults = defaults
        self.notifier = notifier
        self.sources = sources
        self.services = services
        self.fetchTimeout = fetchTimeout
        bars = []
        let enabled = services?.enabledServices ?? [.grok, .cursor]
        if enabled.contains(.claude) {
            claudeWindows = ClaudeUsageParsing.loadingWindows()
        }
        if enabled.contains(.gemini) {
            geminiWindows = GeminiUsageParsing.loadingWindows()
        }
        if enabled.contains(.geminiApp) {
            geminiAppWindows = GeminiAppUsageParsing.loadingWindows()
        }
        if enabled.contains(.openai) {
            openaiWindows = OpenAIUsageParsing.loadingWindows()
        }
        if enabled.contains(.copilot) {
            copilotWindows = CopilotUsageParsing.loadingWindows()
        }
        let stored = Self.loadFocus(from: defaults)
        menuBarFocus = stored
        menuBarKind = stored.kind
    }

    func start() {
        guard timer == nil else { return }
        Task { await refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.refresh()
            }
        }
        if let timer {
            RunLoop.main.add(timer, forMode: .common)
        }
        #if os(macOS)
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleWakeRefresh()
                }
            }
        }
        #endif
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        windowResetRefresh?.cancel()
        windowResetRefresh = nil
        #if os(macOS)
        wakeRefreshTask?.cancel()
        wakeRefreshTask = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        #endif
    }

    #if os(macOS)
    private func scheduleWakeRefresh() {
        wakeRefreshTask?.cancel()
        wakeRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }
    #endif

    /// Call after toggling a service on or off so disabled cards disappear immediately
    /// and newly enabled services show a loading state and refresh right away.
    func handleServiceSelectionChanged() {
        let enabled = enabledServices
        if !enabled.contains(.grok) {
            included[.superGrok] = nil
        }
        if !enabled.contains(.cursor) {
            included[.cursorModels] = nil
            included[.otherModels] = nil
            included[.grokBot] = nil
        }
        bars = QuotaKind.subscriptionCases.compactMap { included[$0] }
        if !enabled.contains(.grok) && !enabled.contains(.cursor) {
            poolShares = []
        }
        if !enabled.contains(.claude) {
            claudeWindows = []
            claudePlanTitle = nil
        } else if claudeWindows.isEmpty {
            claudeWindows = ClaudeUsageParsing.loadingWindows()
        }
        if !enabled.contains(.gemini) {
            geminiWindows = []
        } else if geminiWindows.isEmpty {
            geminiWindows = GeminiUsageParsing.loadingWindows()
        }
        if !enabled.contains(.geminiApp) {
            geminiAppWindows = []
            geminiAppPlanTitle = nil
        } else if geminiAppWindows.isEmpty {
            geminiAppWindows = GeminiAppUsageParsing.loadingWindows()
        }
        if !enabled.contains(.openai) {
            openaiWindows = []
            openaiPlanTitle = nil
        } else if openaiWindows.isEmpty {
            openaiWindows = OpenAIUsageParsing.loadingWindows()
        }
        if !enabled.contains(.copilot) {
            copilotWindows = []
            copilotPlanTitle = nil
        } else if copilotWindows.isEmpty {
            copilotWindows = CopilotUsageParsing.loadingWindows()
        }
        Task { await refresh() }
    }

    /// True when the monitor has a live, ready reading for `service`.
    func hasReadyReading(for service: AIService, now: Date = .now) -> Bool {
        switch service {
        case .grok:
            return bars.contains { $0.kind == .superGrok && $0.isReady }
        case .cursor:
            return bars.contains {
                ($0.kind == .cursorModels || $0.kind == .otherModels || $0.kind == .grokBot) && $0.isReady
            }
        case .claude:
            return claudeWindows.contains { $0.isCurrent(at: now) }
        case .gemini:
            return geminiWindows.contains { $0.isCurrent(at: now) }
        case .geminiApp:
            return geminiAppWindows.contains { $0.isCurrent(at: now) }
        case .openai:
            return openaiWindows.contains { $0.isCurrent(at: now) }
        case .copilot:
            return copilotWindows.contains { $0.isCurrent(at: now) }
        }
    }

    /// True when the monitor has finished fetching `service` and ended with an
    /// unavailable reading rather than loading placeholders or a current reading.
    func hasUnavailableReading(for service: AIService, now: Date = .now) -> Bool {
        guard !hasReadyReading(for: service, now: now) else { return false }
        switch service {
        case .grok:
            let grokBars = bars.filter { $0.kind == .superGrok }
            return !grokBars.isEmpty && !grokBars.contains(where: \.isLoadingPlaceholder)
        case .cursor:
            let cursorBars = bars.filter {
                $0.kind == .cursorModels || $0.kind == .otherModels || $0.kind == .grokBot
            }
            return !cursorBars.isEmpty && !cursorBars.contains(where: \.isLoadingPlaceholder)
        case .claude:
            return hasCompletedUnavailableWindow(in: claudeWindows)
        case .gemini:
            return hasCompletedUnavailableWindow(in: geminiWindows)
        case .geminiApp:
            return hasCompletedUnavailableWindow(in: geminiAppWindows)
        case .openai:
            return hasCompletedUnavailableWindow(in: openaiWindows)
        case .copilot:
            return hasCompletedUnavailableWindow(in: copilotWindows)
        }
    }

    func serviceConnectionState(
        for service: AIService,
        isEnabled: Bool,
        localState: ServiceConnectionState,
        now: Date = .now
    ) -> ServiceConnectionState {
        if hasReadyReading(for: service, now: now) {
            return .connected
        }
        if isEnabled, hasUnavailableReading(for: service, now: now), localState == .connected {
            return .needsSignIn
        }
        return localState
    }

    private func hasCompletedUnavailableWindow<Window: PlanWindowReading>(in windows: [Window]) -> Bool {
        !windows.isEmpty && !windows.contains(where: \.isLoading)
    }

    private func scheduleWindowResetRefresh(now: Date = .now) {
        windowResetRefresh?.cancel()
        windowResetRefresh = nil
        let claudeResets = claudeWindows.compactMap { $0.isCurrent(at: now) ? QuotaParsing.validResetDate($0.reset) : nil }
        let geminiResets = geminiWindows.compactMap { $0.isCurrent(at: now) ? QuotaParsing.validResetDate($0.reset) : nil }
        let geminiAppResets = geminiAppWindows.compactMap { $0.isCurrent(at: now) ? QuotaParsing.validResetDate($0.reset) : nil }
        let openaiResets = openaiWindows.compactMap { $0.isCurrent(at: now) ? QuotaParsing.validResetDate($0.reset) : nil }
        let copilotResets = copilotWindows.compactMap { $0.isCurrent(at: now) ? QuotaParsing.validResetDate($0.reset) : nil }
        let allResets = claudeResets + geminiResets + geminiAppResets + openaiResets + copilotResets
        guard timer != nil, let next = allResets.min() else { return }
        let delay = max(0, next.timeIntervalSince(now)) + 5
        windowResetRefresh = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    func refresh(userInitiated: Bool = false) async {
        if isRefreshing { return }
        let enabled = enabledServices
        guard !enabled.isEmpty else {
            lastUpdated = .now
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        if userInitiated {
            if enabled.contains(.cursor) {
                await CursorQuotaClient.allowKeychainPrompt()
            }
            if enabled.contains(.claude) {
                await ClaudeQuotaClient.allowKeychainPrompt()
            }
            if enabled.contains(.geminiApp) {
                await GeminiAppQuotaClient.allowKeychainPrompt()
            }
        }

        let sources = self.sources
        let timeout = fetchTimeout
        let fetchCursor = enabled.contains(.cursor)
        let fetchGrok = enabled.contains(.grok)
        let fetchClaude = enabled.contains(.claude)
        let fetchGemini = enabled.contains(.gemini)
        let fetchGeminiApp = enabled.contains(.geminiApp)
        let fetchOpenAI = enabled.contains(.openai)
        let fetchCopilot = enabled.contains(.copilot)

        var period: CursorDashboardResult?
        var sand: SandUsageFetch?
        var grok: GrokBillingFetch?
        var claude: ClaudeUsageFetch?
        var gemini: GeminiUsageFetch?
        var geminiApp: GeminiAppUsageFetch?
        var openai: OpenAIUsageFetch?
        var copilot: CopilotUsageFetch?

        var havePeriod = !fetchCursor
        var haveSand = !fetchCursor
        var haveGrok = !fetchGrok
        var haveClaude = !fetchClaude
        var haveGemini = !fetchGemini
        var haveGeminiApp = !fetchGeminiApp
        var haveOpenAI = !fetchOpenAI
        var haveCopilot = !fetchCopilot
        var grokSession = false

        await withTaskGroup(of: QuotaFetch.self) { group in
            if fetchCursor {
                group.addTask {
                    await Task.detached {
                        switch await QuotaFetchTimeout.race(timeout: timeout, work: sources.periodUsage) {
                        case .finished(let result):
                            return QuotaFetch.period(result)
                        case .timedOut:
                            return QuotaFetch.period(.failed(nil))
                        }
                    }.value
                }
                group.addTask {
                    await Task.detached {
                        switch await QuotaFetchTimeout.race(timeout: timeout, work: sources.sandUsage) {
                        case .finished(let fetch):
                            if case .failed(_) = fetch {
                                switch await QuotaFetchTimeout.race(timeout: timeout, work: sources.sandUsage) {
                                case .finished(let retry):
                                    return QuotaFetch.sand(retry)
                                case .timedOut:
                                    return QuotaFetch.sand(.failed(nil))
                                }
                            }
                            return QuotaFetch.sand(fetch)
                        case .timedOut:
                            return QuotaFetch.sand(.failed(nil))
                        }
                    }.value
                }
            }
            if fetchGrok {
                group.addTask {
                    await Task.detached {
                        switch await QuotaFetchTimeout.race(timeout: timeout, work: sources.grokBilling) {
                        case .finished(let fetch):
                            return QuotaFetch.grok(fetch, hasSession: sources.hasGrokSession())
                        case .timedOut:
                            return QuotaFetch.grok(.unavailable, hasSession: sources.hasGrokSession())
                        }
                    }.value
                }
            }
            if fetchClaude {
                group.addTask {
                    await Task.detached {
                        switch await QuotaFetchTimeout.race(timeout: timeout, work: sources.claudeUsage) {
                        case .finished(let fetch):
                            return QuotaFetch.claude(fetch)
                        case .timedOut:
                            return QuotaFetch.claude(.unavailable(await sources.claudeTimedOut()))
                        }
                    }.value
                }
            }
            if fetchGemini {
                group.addTask {
                    await Task.detached {
                        switch await QuotaFetchTimeout.race(timeout: timeout, work: sources.geminiUsage) {
                        case .finished(let fetch):
                            return QuotaFetch.gemini(fetch)
                        case .timedOut:
                            return QuotaFetch.gemini(.unavailable(GeminiUsageCopy.unreachable))
                        }
                    }.value
                }
            }
            if fetchGeminiApp {
                group.addTask {
                    await Task.detached {
                        switch await QuotaFetchTimeout.race(timeout: timeout, work: sources.geminiAppUsage) {
                        case .finished(let fetch):
                            return QuotaFetch.geminiApp(fetch)
                        case .timedOut:
                            return QuotaFetch.geminiApp(.unavailable(await sources.geminiAppTimedOut()))
                        }
                    }.value
                }
            }
            if fetchOpenAI {
                group.addTask {
                    await Task.detached {
                        switch await QuotaFetchTimeout.race(timeout: timeout, work: sources.openaiUsage) {
                        case .finished(let fetch):
                            return QuotaFetch.openai(fetch)
                        case .timedOut:
                            return QuotaFetch.openai(.unavailable(OpenAIUsageCopy.unreachable))
                        }
                    }.value
                }
            }
            if fetchCopilot {
                group.addTask {
                    await Task.detached {
                        switch await QuotaFetchTimeout.race(timeout: timeout, work: sources.copilotUsage) {
                        case .finished(let fetch):
                            return QuotaFetch.copilot(fetch)
                        case .timedOut:
                            return QuotaFetch.copilot(.unavailable(CopilotUsageCopy.unreachable))
                        }
                    }.value
                }
            }
            for await fetch in group {
                switch fetch {
                case .period(let data):
                    period = data
                    havePeriod = true
                case .sand(let data):
                    sand = data
                    haveSand = true
                case .grok(let data, let hasSession):
                    grok = data
                    grokSession = hasSession
                    haveGrok = true
                case .claude(let data):
                    claude = data
                    haveClaude = true
                case .gemini(let data):
                    gemini = data
                    haveGemini = true
                case .geminiApp(let data):
                    geminiApp = data
                    haveGeminiApp = true
                case .openai(let data):
                    openai = data
                    haveOpenAI = true
                case .copilot(let data):
                    copilot = data
                    haveCopilot = true
                }
                applyFetched(
                    enabled: enabled,
                    period: period,
                    havePeriod: havePeriod,
                    sand: sand,
                    haveSand: haveSand,
                    grok: grok,
                    haveGrok: haveGrok,
                    grokSession: grokSession,
                    claude: claude,
                    haveClaude: haveClaude,
                    gemini: gemini,
                    haveGemini: haveGemini,
                    geminiApp: geminiApp,
                    haveGeminiApp: haveGeminiApp,
                    openai: openai,
                    haveOpenAI: haveOpenAI,
                    copilot: copilot,
                    haveCopilot: haveCopilot
                )
            }
        }
    }

    private var included: [QuotaKind: QuotaBar] = [:]

    private func applyFetched(
        enabled: Set<AIService>,
        period: CursorDashboardResult?,
        havePeriod: Bool,
        sand: SandUsageFetch?,
        haveSand: Bool,
        grok: GrokBillingFetch?,
        haveGrok: Bool,
        grokSession: Bool,
        claude: ClaudeUsageFetch?,
        haveClaude: Bool,
        gemini: GeminiUsageFetch?,
        haveGemini: Bool,
        geminiApp: GeminiAppUsageFetch?,
        haveGeminiApp: Bool,
        openai: OpenAIUsageFetch?,
        haveOpenAI: Bool,
        copilot: CopilotUsageFetch?,
        haveCopilot: Bool
    ) {
        if !enabled.contains(.cursor) {
            included[.cursorModels] = nil
            included[.otherModels] = nil
            included[.grokBot] = nil
        }
        if !enabled.contains(.grok) {
            included[.superGrok] = nil
        }

        if enabled.contains(.cursor), havePeriod, let period {
            included[.cursorModels] = nil
            included[.otherModels] = nil
            switch period {
            case .success(let data):
                let models = QuotaParsing.cursorBars(from: data) ?? []
                if models.isEmpty {
                    included[.cursorModels] = .unavailable(
                        .cursorModels,
                        message: QuotaUnavailableCopy.cursorPoolMissing,
                        title: "Cursor"
                    )
                } else {
                    for bar in models {
                        included[bar.kind] = bar
                    }
                }
            case .noToken:
                applyCursorUnavailable(QuotaUnavailableCopy.cursorNoToken)
            case .expired(let rejection):
                applyCursorUnavailable(
                    QuotaUnavailableCopy.explained(QuotaUnavailableCopy.cursorSignInExpired, rejection)
                )
            case .timedOut:
                applyCursorUnavailable(QuotaUnavailableCopy.cursorStateUnreadable)
            case .keychainDenied:
                applyCursorUnavailable(QuotaUnavailableCopy.cursorKeychainDenied)
            case .keychainMissing:
                applyCursorUnavailable(QuotaUnavailableCopy.cursorKeychainMissing)
            case .keychainLocked:
                applyCursorUnavailable(QuotaUnavailableCopy.cursorKeychainLocked)
            case .failed(let rejection):
                applyCursorUnavailable(
                    QuotaUnavailableCopy.explained(QuotaUnavailableCopy.cursorUnreachable, rejection)
                )
            }
        }
        if enabled.contains(.grok), haveGrok, let grok {
            switch grok {
            case .usage(let data):
                if let bar = QuotaParsing.superGrokBar(from: data) {
                    included[.superGrok] = bar
                } else if !retainWeeklySample(
                    .superGrok,
                    expiredMessage: QuotaUnavailableCopy.grokWeekReset,
                    title: "Grok"
                ) {
                    included[.superGrok] = grokSignInFallback(hasSession: grokSession)
                }
            case .outdatedClient:
                included[.superGrok] = .unavailable(
                    .superGrok,
                    message: QuotaUnavailableCopy.grokCLIOutdated,
                    title: "Grok"
                )
            case .unavailable:
                if !retainWeeklySample(
                    .superGrok,
                    expiredMessage: QuotaUnavailableCopy.grokWeekReset,
                    title: "Grok"
                ) {
                    included[.superGrok] = grokSignInFallback(hasSession: grokSession)
                }
            }
        }
        if enabled.contains(.cursor), haveSand, let sand {
            switch sand {
            case .noToken:
                included[.grokBot] = .unavailable(
                    .grokBot,
                    message: QuotaUnavailableCopy.grokBotNoToken
                )
            case .expired(let rejection):
                included[.grokBot] = .unavailable(
                    .grokBot,
                    message: QuotaUnavailableCopy.explained(
                        QuotaUnavailableCopy.grokBotSignInExpired,
                        rejection
                    )
                )
            case .timedOut:
                included[.grokBot] = .unavailable(
                    .grokBot,
                    message: QuotaUnavailableCopy.grokBotStateUnreadable
                )
            case .keychainDenied:
                included[.grokBot] = .unavailable(
                    .grokBot,
                    message: QuotaUnavailableCopy.cursorKeychainDenied
                )
            case .keychainMissing:
                included[.grokBot] = .unavailable(
                    .grokBot,
                    message: QuotaUnavailableCopy.cursorKeychainMissing
                )
            case .keychainLocked:
                included[.grokBot] = .unavailable(
                    .grokBot,
                    message: QuotaUnavailableCopy.cursorKeychainLocked
                )
            case .failed(let rejection):
                included[.grokBot] = .unavailable(
                    .grokBot,
                    message: QuotaUnavailableCopy.explained(
                        QuotaUnavailableCopy.grokBotUnreachable,
                        rejection
                    )
                )
            case .payload(let data):
                if let bar = QuotaParsing.grokBotBar(from: data) {
                    included[.grokBot] = bar
                } else if QuotaParsing.grokBotHasNoAllowance(data) {
                    included[.grokBot] = nil
                } else if !retainWeeklySample(
                    .grokBot,
                    expiredMessage: QuotaUnavailableCopy.grokBotWeekReset
                ) {
                    included[.grokBot] = nil
                }
            }
        }

        bars = QuotaKind.subscriptionCases.compactMap { included[$0] }
        let billingData: Data? = {
            guard haveGrok, let grok, case .usage(let data) = grok else { return nil }
            return data
        }()
        poolShares = QuotaParsing.explicitPoolShares(billingJSON: billingData) ?? []

        if !enabled.contains(.claude) {
            claudeWindows = []
            claudePlanTitle = nil
        } else if haveClaude, let claude {
            switch claude {
            case .payload(let data, let plan):
                claudeWindows = ClaudeUsageParsing.windows(from: data)
                if let plan { claudePlanTitle = plan }
            case .unavailable(let message):
                let keepPrevious = message == ClaudeUsageCopy.unreachable
                    && claudeWindows.contains { $0.isCurrent(at: .now) }
                if !keepPrevious {
                    claudeWindows = ClaudeUsageParsing.unavailableWindows(message)
                }
            }
        }

        if !enabled.contains(.gemini) {
            geminiWindows = []
        } else if haveGemini, let gemini {
            switch gemini {
            case .payload(let data):
                geminiWindows = GeminiUsageParsing.windows(from: data)
            case .unavailable(let message):
                let keepPrevious = message == GeminiUsageCopy.unreachable
                    && geminiWindows.contains { $0.isCurrent(at: .now) }
                if !keepPrevious {
                    geminiWindows = GeminiUsageParsing.unavailableWindows(message)
                }
            }
        }

        if !enabled.contains(.geminiApp) {
            geminiAppWindows = []
            geminiAppPlanTitle = nil
        } else if haveGeminiApp, let geminiApp {
            switch geminiApp {
            case .payload(let windows, let plan):
                geminiAppWindows = windows
                if let plan { geminiAppPlanTitle = plan }
            case .unavailable(let message):
                let keepPrevious = (message == GeminiAppUsageCopy.unreachable || message == GeminiAppUsageCopy.rateLimited)
                    && geminiAppWindows.contains { $0.isCurrent(at: .now) }
                if !keepPrevious {
                    geminiAppWindows = GeminiAppUsageParsing.unavailableWindows(message)
                }
            }
        }

        if !enabled.contains(.openai) {
            openaiWindows = []
            openaiPlanTitle = nil
        } else if haveOpenAI, let openai {
            switch openai {
            case .payload(let data):
                let parsed = OpenAIUsageParsing.parse(from: data)
                openaiWindows = parsed.windows
                if let plan = parsed.planTitle { openaiPlanTitle = plan }
            case .unavailable(let message):
                let keepPrevious = message == OpenAIUsageCopy.unreachable
                    && openaiWindows.contains { $0.isCurrent(at: .now) }
                if !keepPrevious {
                    openaiWindows = OpenAIUsageParsing.unavailableWindows(message)
                }
            }
        }

        if !enabled.contains(.copilot) {
            copilotWindows = []
            copilotPlanTitle = nil
        } else if haveCopilot, let copilot {
            switch copilot {
            case .payload(let data):
                let parsed = CopilotUsageParsing.parse(from: data)
                copilotWindows = parsed.windows
                if let plan = parsed.planTitle { copilotPlanTitle = plan }
            case .unavailable(let message):
                let keepPrevious = message == CopilotUsageCopy.unreachable
                    && copilotWindows.contains { $0.isCurrent(at: .now) }
                if !keepPrevious {
                    copilotWindows = CopilotUsageParsing.unavailableWindows(message)
                }
            }
        }

        if haveClaude || haveGemini || haveGeminiApp || haveOpenAI || haveCopilot {
            scheduleWindowResetRefresh()
        }

        lastUpdated = .now
        if havePeriod, haveSand, haveGrok {
            let next = menuBarFocus.advanced(by: bars)
            menuBarFocus = next
            menuBarKind = next.kind
            saveFocus(next)
        }
        evaluateBurns()
    }

    private func applyCursorUnavailable(_ message: String) {
        included[.cursorModels] = .unavailable(.cursorModels, message: message)
        included[.otherModels] = .unavailable(.otherModels, message: message)
    }

    /// Ordinary Grok miss when there is no earlier week to keep or expire.
    /// No session still leaves the row off.
    private func grokSignInFallback(hasSession: Bool) -> QuotaBar? {
        guard hasSession else { return nil }
        return .unavailable(
            .superGrok,
            message: GrokSignInSource.current(defaults).usesGrokApp
                ? QuotaUnavailableCopy.grokUnavailable
                : QuotaUnavailableCopy.grokCLISignInAgain,
            title: "Grok"
        )
    }

    /// Missing weekly sample. Keeps the previous ready bar only while its reset
    /// is still ahead. After that reset, shows `expiredMessage` and remembers
    /// the reset so the next miss stays on that hint. A sample with no reset
    /// date is not kept. Returns false when the caller should use its ordinary
    /// fallback (sign-in copy, or no row).
    private func retainWeeklySample(
        _ kind: QuotaKind,
        expiredMessage: String,
        title: String? = nil
    ) -> Bool {
        if let kept = lastReady(kind) {
            included[kind] = kept
            return true
        }
        if let reset = passedReset(kind) {
            included[kind] = .unavailable(
                kind,
                message: expiredMessage,
                title: title,
                reset: reset
            )
            return true
        }
        return false
    }

    /// Last ready sample, only while its reset is still in the future.
    /// Grok and Grok Bot both use this. A sample with no reset date is not kept.
    private func lastReady(_ kind: QuotaKind, now: Date = .now) -> QuotaBar? {
        guard let bar = included[kind], bar.state == .ready, let reset = bar.periodEnd else {
            return nil
        }
        return reset > now ? bar : nil
    }

    /// Reset instant of the current sample once that instant is no longer in the future.
    /// Kept on the unavailable bar so the next miss still shows the week-reset hint.
    private func passedReset(_ kind: QuotaKind, now: Date = .now) -> Date? {
        guard let reset = included[kind]?.periodEnd, reset <= now else {
            return nil
        }
        return reset
    }

    private static let menuBarKindKey = "com.grokcursorusage.menuBar.kind"

    private static func menuBarPercentKey(_ kind: QuotaKind) -> String {
        "com.grokcursorusage.menuBar.percent.\(kind.rawValue)"
    }

    private static func loadFocus(from defaults: UserDefaults) -> QuotaMenuBarFocus {
        var percents: [QuotaKind: Double] = [:]
        for kind in QuotaKind.allCases {
            guard defaults.object(forKey: menuBarPercentKey(kind)) != nil else { continue }
            percents[kind] = defaults.double(forKey: menuBarPercentKey(kind))
        }
        let kind = defaults.string(forKey: menuBarKindKey).flatMap(QuotaKind.init(rawValue:))
        return QuotaMenuBarFocus(kind: kind, percents: percents)
    }

    private func saveFocus(_ focus: QuotaMenuBarFocus) {
        if let kind = focus.kind {
            defaults.set(kind.rawValue, forKey: Self.menuBarKindKey)
        } else {
            defaults.removeObject(forKey: Self.menuBarKindKey)
        }
        for kind in QuotaKind.allCases {
            let key = Self.menuBarPercentKey(kind)
            if let percent = focus.percents[kind] {
                defaults.set(percent, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
    }

    private func evaluateBurns() {
        let dayKey = LocalDay.dateKey(for: .now)
        for bar in bars {
            guard bar.state == .ready else { continue }
            let prefix = "com.grokcursorusage.quota.\(bar.kind.rawValue)"
            let storedDay = defaults.string(forKey: "\(prefix).day")
            let storedStart = defaults.object(forKey: "\(prefix).startUsed") as? Double
            let storedSteps = defaults.object(forKey: "\(prefix).steps") as? Int
            let notifiedSteps = storedSteps ?? (defaults.bool(forKey: "\(prefix).notified") ? 1 : 0)
            let decision = QuotaBurnEvaluator.evaluate(
                dayKey: dayKey,
                usedFraction: bar.usedPercent / 100,
                storedDayKey: storedDay,
                storedStartUsed: storedStart,
                notifiedSteps: notifiedSteps,
                mode: notifier.repeatMode,
                stepPercent: notifier.stepPercent,
                periodStart: bar.periodStart,
                periodEnd: bar.periodEnd,
                storedPeriodStart: storedDate("\(prefix).periodStart"),
                storedPeriodEnd: storedDate("\(prefix).periodEnd")
            )
            defaults.set(dayKey, forKey: "\(prefix).day")
            defaults.set(decision.startUsed, forKey: "\(prefix).startUsed")
            defaults.set(decision.notifiedSteps, forKey: "\(prefix).steps")
            defaults.removeObject(forKey: "\(prefix).notified")
            if let start = bar.periodStart {
                defaults.set(start.timeIntervalSince1970, forKey: "\(prefix).periodStart")
            }
            if let end = bar.periodEnd {
                defaults.set(end.timeIntervalSince1970, forKey: "\(prefix).periodEnd")
            }
            if decision.shouldNotify {
                notifier.postQuotaBurn(
                    bar: bar,
                    dayKey: dayKey,
                    climbedPercent: decision.notifiedSteps * notifier.stepPercent
                )
            }
        }
    }

    private func storedDate(_ key: String) -> Date? {
        guard defaults.object(forKey: key) != nil else { return nil }
        return Date(timeIntervalSince1970: defaults.double(forKey: key))
    }
}

private enum QuotaFetch: Sendable {
    case period(CursorDashboardResult)
    case sand(SandUsageFetch)
    case grok(GrokBillingFetch, hasSession: Bool)
    case claude(ClaudeUsageFetch)
    case gemini(GeminiUsageFetch)
    case geminiApp(GeminiAppUsageFetch)
    case openai(OpenAIUsageFetch)
    case copilot(CopilotUsageFetch)
}
