import SwiftUI
import UIKit

struct PhoneScreen: View {
    @Bindable var reader: QuotaSnapshotReader
    @Bindable var appearance: AppearancePreferenceStore
    @State private var now = Date.now
    @State private var isRefreshing = false
    @State private var refreshFeedback: String?
    @State private var feedbackGeneration = 0
    @State private var contentHeight: CGFloat = 0
    @State private var viewportHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            viewerStack
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .scrollDisabled(contentFitsViewport)
        .background { ViewerBackdrop() }
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { viewportHeight = Self.safeViewportHeight(from: geo) }
                    .onChange(of: geo.size) { _, _ in
                        viewportHeight = Self.safeViewportHeight(from: geo)
                    }
            }
        }
        .task {
            while !Task.isCancelled {
                now = .now
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var contentFitsViewport: Bool {
        guard contentHeight > 0, viewportHeight > 0 else { return true }
        return contentHeight <= viewportHeight + 1
    }

    private static func safeViewportHeight(from geo: GeometryProxy) -> CGFloat {
        let proposed = geo.size.height
        let insetTotal = geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
        if insetTotal > 0 {
            return max(0, proposed - insetTotal)
        }
        if proposed >= 900 {
            return proposed - IOSGlass.portraitChromeFallback
        }
        return proposed
    }

    private var viewerStack: some View {
        GlassEffectContainer(spacing: IOSGlass.stackSpacing) {
            VStack(alignment: .leading, spacing: IOSGlass.stackSpacing) {
                header
                if let snapshot = reader.snapshot {
                    if !snapshotHasAnyService(snapshot) {
                        emptyPools
                    } else {
                        let timeZone = activeTimeZone(for: snapshot)
                        if showsGrokOrCursor(snapshot) {
                            subscriptionCard(snapshot, timeZone: timeZone)
                        }
                        if showsService(.claude, in: snapshot), !snapshot.claudeWindows.isEmpty {
                            PlanUsagePhoneCard(
                                title: snapshot.claudeCardTitle,
                                windows: snapshot.claudeWindows,
                                now: now,
                                timeZone: timeZone
                            )
                        }
                        if showsService(.gemini, in: snapshot) {
                            ForEach(GeminiUsageParsing.cardSections(from: snapshot.geminiWindows)) { section in
                                PlanUsagePhoneCard(
                                    title: section.title,
                                    windows: section.windows,
                                    now: now,
                                    timeZone: timeZone
                                )
                            }
                        }
                        if showsService(.geminiApp, in: snapshot), !snapshot.geminiAppWindows.isEmpty {
                            PlanUsagePhoneCard(
                                title: snapshot.geminiAppCardTitle,
                                windows: snapshot.geminiAppWindows,
                                now: now,
                                timeZone: timeZone
                            )
                        }
                        if showsService(.openai, in: snapshot), !snapshot.openaiWindows.isEmpty {
                            PlanUsagePhoneCard(
                                title: snapshot.openaiCardTitle,
                                windows: snapshot.openaiWindows,
                                now: now,
                                timeZone: timeZone
                            )
                        }
                        if showsService(.copilot, in: snapshot), !snapshot.copilotWindows.isEmpty {
                            PlanUsagePhoneCard(
                                title: snapshot.copilotCardTitle,
                                windows: snapshot.copilotWindows,
                                now: now,
                                timeZone: timeZone
                            )
                        }
                    }
                } else {
                    emptyState
                }
                feedbackFooter
            }
            .padding(.horizontal, IOSGlass.screenHorizontalPadding)
            .padding(.top, IOSGlass.screenTopPadding)
            .padding(.bottom, IOSGlass.screenBottomPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { contentHeight = geo.size.height }
                    .onChange(of: geo.size.height) { _, height in
                        contentHeight = height
                    }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: IOSGlass.headerSpacing) {
            VStack(alignment: .leading, spacing: IOSGlass.titleStampSpacing) {
                HStack(alignment: .center, spacing: 12) {
                    Text("AI Usage Meter")
                        .font(.largeTitle.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    refreshButton
                }
                Text(statusLine)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if let refreshFeedback {
                    Text(refreshFeedback)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .accessibilityAddTraits(.updatesFrequently)
                }
            }
            AppearancePicker(preference: $appearance.preference)
                .controlSize(.small)
        }
    }

    private var refreshButton: some View {
        Button(action: refreshFromICloud) {
            ZStack {
                Text("Refresh")
                    .font(.subheadline.weight(.semibold))
                    .opacity(isRefreshing ? 0 : 1)
                if isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                }
            }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .tint(.blue)
        .disabled(isRefreshing)
        .accessibilityLabel("Refresh")
        .accessibilityHint("Re-read the latest subscription snapshot from iCloud")
        .accessibilityValue(isRefreshing ? "Refreshing" : "Idle")
    }

    private func refreshFromICloud() {
        guard !isRefreshing else { return }
        isRefreshing = true
        refreshFeedback = nil
        feedbackGeneration += 1
        Task { @MainActor in
            let result = await reader.refresh()
            isRefreshing = false
            presentRefreshFeedback(result)
        }
    }

    private func presentRefreshFeedback(_ result: QuotaSnapshotRefreshResult) {
        refreshFeedback = result.nearbyStampFeedback
        feedbackGeneration += 1
        let generation = feedbackGeneration
        UIAccessibility.post(notification: .announcement, argument: result.stampFeedback)
        guard refreshFeedback != nil else { return }
        Task { @MainActor in
            try? await Task.sleep(for: QuotaSnapshotRefreshPolicy.feedbackDuration)
            if generation == feedbackGeneration {
                refreshFeedback = nil
            }
        }
    }

    private var feedbackFooter: some View {
        VStack(spacing: 4) {
            SendFeedbackButton()
                .font(.footnote.weight(.semibold))
                .buttonStyle(.borderless)
            Text("Opens a mail draft. If that can’t open, the address is shown so you can copy it. Nothing is sent until you send it.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    private var statusLine: String {
        guard let snapshot = reader.snapshot else {
            return "Waiting for the Mac"
        }
        return snapshot.statusLine(now: now)
    }

    private var emptyState: some View {
        ViewerGlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: "icloud.slash")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Open AI Usage Meter on the Mac while this iPhone is signed into the same iCloud account")
                    .font(.body)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var emptyPools: some View {
        ViewerGlassCard {
            Text("No usage pools on this Mac")
                .font(.body)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("No usage pools on this Mac")
    }

    private func showsService(_ service: AIService, in snapshot: QuotaSnapshot) -> Bool {
        if snapshot.enabledServices.isEmpty {
            return true
        }
        return snapshot.enabledServices.contains(service)
    }

    private func showsGrokOrCursor(_ snapshot: QuotaSnapshot) -> Bool {
        if snapshot.enabledServices.isEmpty {
            return !snapshot.bars.isEmpty
        }
        return snapshot.enabledServices.contains(.grok) || snapshot.enabledServices.contains(.cursor)
    }

    private func snapshotHasAnyService(_ snapshot: QuotaSnapshot) -> Bool {
        if showsGrokOrCursor(snapshot) && !snapshot.bars.isEmpty { return true }
        if showsService(.claude, in: snapshot) && !snapshot.claudeWindows.isEmpty { return true }
        if showsService(.gemini, in: snapshot) && !snapshot.geminiWindows.isEmpty { return true }
        if showsService(.geminiApp, in: snapshot) && !snapshot.geminiAppWindows.isEmpty { return true }
        if showsService(.openai, in: snapshot) && !snapshot.openaiWindows.isEmpty { return true }
        if showsService(.copilot, in: snapshot) && !snapshot.copilotWindows.isEmpty { return true }
        return false
    }

    private func activeTimeZone(for snapshot: QuotaSnapshot) -> TimeZone {
        if let id = snapshot.timeZoneIdentifier, let zone = TimeZone(identifier: id) {
            return zone
        }
        return appearance.resolvedTimeZone
    }

    private func subscriptionCard(_ snapshot: QuotaSnapshot, timeZone: TimeZone) -> some View {
        UltraUsagePhoneCard(
            bars: snapshot.bars,
            poolShares: snapshot.poolShares,
            grokEnabled: snapshot.enabledServices.isEmpty || snapshot.enabledServices.contains(.grok),
            cursorEnabled: snapshot.enabledServices.isEmpty || snapshot.enabledServices.contains(.cursor),
            now: now,
            timeZone: timeZone
        )
    }
}

private struct PlanUsagePhoneCard<Window: PlanWindowReading>: View {
    let title: String
    let windows: [Window]
    let now: Date
    let timeZone: TimeZone

    var body: some View {
        ViewerGlassCard {
            VStack(alignment: .leading, spacing: 10) {
                if windows.isEmpty {
                    cardTitle
                }
                ForEach(Array(windows.enumerated()), id: \.element.id) { index, window in
                    meter(window, showsCardTitle: index == 0)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var cardTitle: some View {
        Text(title)
            .font(.title2.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .accessibilityAddTraits(.isHeader)
    }

    private func meter(_ window: Window, showsCardTitle: Bool) -> some View {
        let pace = window.pace(at: now)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 6) {
                VStack(alignment: .leading, spacing: 0) {
                    if showsCardTitle {
                        cardTitle
                    }
                    Text(window.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 4)
                if window.isCurrent(at: now) {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(window.usedText)
                            .font(.callout.weight(.semibold).monospacedDigit())
                            .foregroundStyle(usageFillColor(displayedPercent: window.displayedPercent))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        if let pace {
                            Text(pace.text)
                                .font(.callout.weight(.semibold).monospacedDigit())
                                .foregroundStyle(subscriptionPaceColor(pace))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                    }
                }
            }

            if window.isCurrent(at: now) {
                PhoneSegmentedAllowanceBar(
                    segments: [
                        PhoneSegmentedAllowanceBar.Segment(
                            id: window.id,
                            fraction: window.fillFraction,
                            color: usageFillColor(displayedPercent: window.displayedPercent)
                        ),
                    ],
                    height: 10
                )
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
            } else {
                Text(window.hint(at: now))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let line = window.resetLine(at: now, timeZone: timeZone) {
                Text(line)
                    .font(.caption2)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }
}

/// One shared weekly bar. The total is the highest ready pool.
private struct UltraUsagePhoneCard: View {
    var bars: [SnapshotQuotaBar]
    var poolShares: [QuotaParsing.PoolShare]
    var grokEnabled: Bool = true
    var cursorEnabled: Bool = true
    var now: Date
    var timeZone: TimeZone = .current

    /// Blue, yellow, red. Grok is a meter of the same total, not a fourth share.
    private static let segmentOrder: [QuotaKind] = [.grokBot, .cursorModels, .otherModels]
    /// Ready readings that can set the total, including Grok.
    private static let allowanceOrder: [QuotaKind] = [.grokBot, .cursorModels, .otherModels, .superGrok]

    private var cardTitle: String {
        SubscriptionPlanName.dynamicGrokCursorTitle(
            readyTitles: readySamples.map { ($0.kind, $0.label) },
            grokEnabled: grokEnabled,
            cursorEnabled: cursorEnabled
        )
    }

    var body: some View {
        ViewerGlassCard {
            VStack(alignment: .leading, spacing: 14) {
                Text(cardTitle)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)

                combinedBar

                if let shares = splitShares {
                    legend(shares)
                }

                if !resetLines.isEmpty {
                    VStack(spacing: 2) {
                        ForEach(resetLines, id: \.self) { line in
                            Text(line)
                                .font(.body)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .minimumScaleFactor(0.75)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                    }
                }

                if combined == nil, !unavailableNotes.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(unavailableNotes, id: \.self) { note in
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var readySamples: [SnapshotQuotaBar] {
        Self.allowanceOrder.compactMap { kind in
            guard let bar = bars.first(where: { $0.kind == kind }),
                  bar.isReady,
                  !bar.isLoadingPlaceholder
            else { return nil }
            return bar
        }
    }

    private var combined: (usedPercent: Double, pace: QuotaPace?)? {
        QuotaParsing.combinedAllowance(
            readySamples.map {
                QuotaParsing.AllowanceSample(
                    usedPercent: $0.allowanceUsedPercent,
                    start: $0.periodStart,
                    end: $0.periodEnd
                )
            },
            now: now
        )
    }

    /// Named shares that add up to the total. Nil when the snapshot has no split.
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

    private var drawnSegments: [PhoneSegmentedAllowanceBar.Segment] {
        if let shares = splitShares {
            let fractions = QuotaParsing.sharedPoolTrackFractions(
                totalPercent: combined?.usedPercent,
                shares: shares.map(\.percent)
            )
            return zip(shares, fractions).compactMap { share, fraction in
                guard fraction > 0 else { return nil }
                return PhoneSegmentedAllowanceBar.Segment(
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
                return PhoneSegmentedAllowanceBar.Segment(
                    id: "total-\(index)",
                    fraction: fraction,
                    color: usageFillColor(displayedPercent: displayedTotalPercent)
                )
            }
    }

    private var combinedBar: some View {
        HStack(alignment: .center, spacing: 10) {
            PhoneSegmentedAllowanceBar(
                segments: drawnSegments,
                height: 10
            )
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)

            VStack(alignment: .trailing, spacing: 1) {
                Text(totalUsedText)
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(totalUsageColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if let pace = combined?.pace {
                    Text(pace.text)
                        .font(.title2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(subscriptionPaceColor(pace))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(totalAccessibility)
        }
    }

    private var totalUsedText: String {
        guard combined != nil else { return "—" }
        return "\(displayedTotalPercent)% used"
    }

    private var displayedTotalPercent: Int {
        Int((combined?.usedPercent ?? 0).rounded())
    }

    /// Matches the single bar. The dash stays the current primary color.
    private var totalUsageColor: Color {
        guard combined != nil else { return .primary }
        return usageFillColor(displayedPercent: displayedTotalPercent)
    }

    private var totalAccessibility: String {
        guard let combined else { return "Ultra usage unavailable" }
        if let pace = combined.pace {
            return "Ultra usage, \(totalUsedText), \(pace.text)"
        }
        return "Ultra usage, \(totalUsedText)"
    }

    /// Ready pools that print as the same minute in `timeZone` share one reset line.
    private var sharedReset: Date? {
        let resets = readySamples.compactMap(\.periodEnd)
        guard resets.count == readySamples.count,
              QuotaParsing.subscriptionResetsShareOneLine(resets, timeZone: timeZone) else {
            return nil
        }
        return resets.first
    }

    /// The shared minute, or each distinct reset when the pools differ.
    private var resetLines: [String] {
        if let reset = sharedReset {
            return [QuotaParsing.subscriptionResetLine(reset: reset, now: now, timeZone: timeZone)]
        }
        var lines: [String] = []
        for sample in readySamples {
            guard let reset = sample.periodEnd else { continue }
            let line = QuotaParsing.subscriptionResetLine(reset: reset, now: now, timeZone: timeZone)
            if !lines.contains(line) {
                lines.append(line)
            }
        }
        return lines
    }

    /// Sign-in and week-reset hints for pools that are not ready.
    private var unavailableNotes: [String] {
        var lines: [String] = []
        for kind in QuotaKind.subscriptionCases {
            guard let bar = bars.first(where: { $0.kind == kind }),
                  !bar.isReady,
                  !bar.isLoadingPlaceholder
            else { continue }
            let note = bar.unavailableMessage ?? bar.detail
            guard !note.isEmpty, !lines.contains(note) else { continue }
            lines.append(note)
        }
        return lines
    }

    private func legend(_ shares: [QuotaParsing.PoolShare]) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(shares) { share in
                legendColumn(share)
            }
        }
    }

    private func legendColumn(_ share: QuotaParsing.PoolShare) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle()
                    .fill(segmentColor(share.kind))
                    .frame(width: 9, height: 9)
                    .accessibilityHidden(true)
                Text(legendTitle(share.kind))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            Text(legendPercent(share))
                .font(.title3.weight(.semibold).monospacedDigit())
                .foregroundStyle(legendPercentColor(share))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(legendTitle(share.kind)), \(legendPercent(share))")
    }

    private func legendTitle(_ kind: QuotaKind) -> String {
        switch kind {
        case .grokBot: return "Grok Bot"
        case .cursorModels: return "Grok Build"
        case .otherModels: return "Other"
        default: return kind.title
        }
    }

    private func legendPercent(_ share: QuotaParsing.PoolShare) -> String {
        "\(Int(share.percent.rounded()))% used"
    }

    /// The dot keeps the app color. The percent text changes only at 50 and 80.
    private func legendPercentColor(_ share: QuotaParsing.PoolShare) -> Color {
        usageLevelColor(
            displayedPercent: Int(share.percent.rounded()),
            unchanged: segmentColor(share.kind)
        )
    }

    private func segmentColor(_ kind: QuotaKind) -> Color {
        switch kind {
        case .grokBot: return .blue
        case .cursorModels: return .yellow
        case .otherModels: return .red
        default: return .gray
        }
    }
}

private struct PhoneSegmentedAllowanceBar: View {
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
                    .fill(.tertiary)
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

/// Subscription pace label. Green under, yellow on pace or slightly over,
/// red when over by 5 or more.
private func subscriptionPaceColor(_ pace: QuotaPace) -> Color {
    switch pace.colorBand {
    case .green: return .green
    case .yellow: return .yellow
    case .red: return .red
    }
}

private func usageLevelColor(displayedPercent: Int, unchanged: Color) -> Color {
    switch UsageTextLevel.level(displayedPercent: displayedPercent) {
    case .unchanged: return unchanged
    case .yellow: return .yellow
    case .red: return .red
    }
}

/// Single Ultra Usage bar and the total "% used" label.
private func usageFillColor(displayedPercent: Int) -> Color {
    switch UsageFillLevel.level(displayedPercent: displayedPercent) {
    case .green: return .green
    case .yellow: return .yellow
    case .red: return .red
    }
}
