import Foundation
import Observation
#if canImport(SwiftUI)
import SwiftUI
#else
enum ColorScheme: Equatable {
    case light
    case dark
}
#endif
#if os(macOS)
import AppKit
#endif

enum AppearancePreference: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

#if os(macOS)
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
#endif

    static func resolved(stored rawValue: String?) -> AppearancePreference {
        rawValue.flatMap(AppearancePreference.init(rawValue:)) ?? .system
    }
}

/// Time zone selection backed by IANA time zone identifiers. Uses only the OS
/// time zone table and never requests Location Services.
enum TimeZonePreference {
    static let storageKey = "com.grokcursorusage.timeZoneIdentifier"
    static let systemSelection = ""

    struct Option: Identifiable, Hashable, Sendable {
        let id: String
        let offsetSeconds: Int
        let displayName: String
    }

    static func normalized(stored identifier: String?) -> String {
        guard let trimmed = identifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              TimeZone(identifier: trimmed) != nil
        else {
            return systemSelection
        }
        return trimmed
    }

    static func resolved(stored identifier: String?) -> TimeZone {
        let id = normalized(stored: identifier)
        if !id.isEmpty, let zone = TimeZone(identifier: id) {
            return zone
        }
        return .current
    }

    static func storedTimeZone(defaults: UserDefaults = .standard) -> TimeZone {
        resolved(stored: defaults.string(forKey: storageKey))
    }

    static func abbreviation(for timeZone: TimeZone, at date: Date = .now) -> String {
        if let abbrev = timeZone.abbreviation(for: date), !abbrev.isEmpty {
            return abbrev
        }
        return utcOffsetLabel(for: timeZone, at: date)
    }

    static func utcOffsetLabel(for timeZone: TimeZone, at date: Date = .now) -> String {
        let totalMinutes = timeZone.secondsFromGMT(for: date) / 60
        let sign = totalMinutes >= 0 ? "+" : "-"
        let absMinutes = abs(totalMinutes)
        let hours = absMinutes / 60
        let minutes = absMinutes % 60
        return String(format: "UTC%@%02d:%02d", sign, hours, minutes)
    }

    static func readableIdentifier(_ identifier: String) -> String {
        identifier
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "/", with: " / ")
    }

    static func systemLabel(at date: Date = .now) -> String {
        let current = TimeZone.current
        let name = readableIdentifier(current.identifier)
        let abbrev = abbreviation(for: current, at: date)
        return "System (\(name) · \(abbrev))"
    }

    static func currentTimePreview(for timeZone: TimeZone, at date: Date = .now) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US")
        formatter.timeZone = timeZone
        formatter.dateFormat = "h:mm a"
        let clock = formatter.string(from: date)
        let abbrev = abbreviation(for: timeZone, at: date)
        let offset = utcOffsetLabel(for: timeZone, at: date)
        if abbrev.hasPrefix("GMT+") || abbrev.hasPrefix("GMT-") || abbrev == offset {
            return "\(clock) (\(offset))"
        }
        return "\(clock) \(abbrev) (\(offset))"
    }

    private static let modernIdentifierReplacements: [String: String] = [
        "Asia/Calcutta": "Asia/Kolkata",
        "Asia/Katmandu": "Asia/Kathmandu",
        "Asia/Rangoon": "Asia/Yangon",
        "Asia/Saigon": "Asia/Ho_Chi_Minh",
        "Europe/Kiev": "Europe/Kyiv",
    ]

    static func allOptions(at date: Date = .now) -> [Option] {
        var ids = Set(TimeZone.knownTimeZoneIdentifiers.map { id in
            if let modern = modernIdentifierReplacements[id], TimeZone(identifier: modern) != nil {
                return modern
            }
            return id
        })
        ids.insert("UTC")
        return ids.compactMap { id -> Option? in
            guard let zone = TimeZone(identifier: id) else { return nil }
            let offset = zone.secondsFromGMT(for: date)
            let offsetStr = utcOffsetLabel(for: zone, at: date)
            let readable = readableIdentifier(id)
            let abbrev = zone.abbreviation(for: date)
            let displayName: String
            if let abbrev,
               !abbrev.isEmpty,
               !abbrev.hasPrefix("GMT+"),
               !abbrev.hasPrefix("GMT-"),
               abbrev != readable {
                displayName = "\(offsetStr) · \(readable) (\(abbrev))"
            } else {
                displayName = "\(offsetStr) · \(readable)"
            }
            return Option(id: id, offsetSeconds: offset, displayName: displayName)
        }
        .sorted { lhs, rhs in
            if lhs.offsetSeconds != rhs.offsetSeconds {
                return lhs.offsetSeconds < rhs.offsetSeconds
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }
}

@MainActor
@Observable
final class AppearancePreferenceStore {
    static let storageKey = "com.grokcursorusage.appearancePreference"
    static let scaleKey = "com.grokcursorusage.interfaceScale"
    static let timeZoneKey = TimeZonePreference.storageKey

    var preference: AppearancePreference {
        didSet {
            guard preference != oldValue else { return }
            defaults.set(preference.rawValue, forKey: Self.storageKey)
        }
    }

    /// Selected IANA time zone identifier, or empty string for System.
    var timeZoneIdentifier: String {
        didSet {
            let normalized = TimeZonePreference.normalized(stored: timeZoneIdentifier)
            if normalized != timeZoneIdentifier {
                timeZoneIdentifier = normalized
                return
            }
            guard timeZoneIdentifier != oldValue else { return }
            if timeZoneIdentifier.isEmpty {
                defaults.removeObject(forKey: Self.timeZoneKey)
            } else {
                defaults.set(timeZoneIdentifier, forKey: Self.timeZoneKey)
            }
        }
    }

    var resolvedTimeZone: TimeZone {
        TimeZonePreference.resolved(stored: timeZoneIdentifier)
    }

    var isCustomTimeZone: Bool {
        !timeZoneIdentifier.isEmpty
    }

    /// What the system is using right now. The menu follows this when Appearance is System.
    private(set) var systemScheme: ColorScheme

    var resolvedScheme: ColorScheme {
        preference.colorScheme ?? systemScheme
    }

    /// `MenuMetrics.defaultScale` reads as 100%. The slider moves around that.
    var interfaceScale: Double {
        didSet {
            let clamped = MenuMetrics.clamp(interfaceScale)
            if clamped != interfaceScale {
                interfaceScale = clamped
                return
            }
            guard interfaceScale != oldValue else { return }
            defaults.set(interfaceScale, forKey: Self.scaleKey)
        }
    }

    private let defaults: UserDefaults
    private var isObservingSystem = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        preference = AppearancePreference.resolved(
            stored: defaults.string(forKey: Self.storageKey)
        )
        timeZoneIdentifier = TimeZonePreference.normalized(
            stored: defaults.string(forKey: Self.timeZoneKey)
        )
        let stored = defaults.object(forKey: Self.scaleKey) as? Double
        interfaceScale = MenuMetrics.clamp(stored ?? MenuMetrics.defaultScale)
        systemScheme = Self.currentSystemScheme()
    }

#if os(macOS)
    var resolvedNSAppearance: NSAppearance {
        switch resolvedScheme {
        case .dark: NSAppearance(named: .darkAqua)!
        case .light: NSAppearance(named: .aqua)!
        @unknown default: NSAppearance(named: .aqua)!
        }
    }

    func startObservingSystemAppearance() {
        guard !isObservingSystem else { return }
        isObservingSystem = true
        refreshSystemScheme()
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshSystemScheme()
            }
        }
    }

    func refreshSystemScheme() {
        let next = Self.currentSystemScheme()
        if next != systemScheme {
            systemScheme = next
        }
    }

    private static func currentSystemScheme() -> ColorScheme {
        let appearance = NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing()
        let match = appearance.bestMatch(from: [.darkAqua, .aqua])
        return match == .darkAqua ? .dark : .light
    }
#else
    private static func currentSystemScheme() -> ColorScheme { .light }
#endif
}

/// Sizes for the Mac menu. `defaultScale` is shown as 100%, and Text Size runs
/// from 75% to 125% of it.
enum MenuMetrics {
    static let defaultScale = 0.9375
    static let minimumPercent = 75.0
    static let maximumPercent = 125.0
    static let percentStep = 5.0
    static let minimumScale = defaultScale * minimumPercent / 100
    static let maximumScale = defaultScale * maximumPercent / 100
    static let baseWidth: CGFloat = 360

    static func percent(for scale: Double) -> Double {
        scale / defaultScale * 100
    }

    static func scale(forPercent percent: Double) -> Double {
        clamp(defaultScale * percent / 100)
    }

    static func clamp(_ scale: Double) -> Double {
        min(max(scale, minimumScale), maximumScale)
    }

    static func width(for scale: Double) -> CGFloat {
        baseWidth * clamp(scale)
    }

    static func points(_ original: CGFloat, scale: Double) -> CGFloat {
        original * clamp(scale)
    }

    #if canImport(SwiftUI)
    static func font(
        _ original: CGFloat,
        scale: Double,
        weight: Font.Weight = .regular,
        monospaced: Bool = false
    ) -> Font {
        let size = points(original, scale: scale)
        if monospaced {
            return .system(size: size, weight: weight, design: .monospaced)
        }
        return .system(size: size, weight: weight)
    }
    #endif
}

#if canImport(SwiftUI)
private struct MenuScaleKey: EnvironmentKey {
    static let defaultValue = MenuMetrics.defaultScale
}

extension EnvironmentValues {
    var menuScale: Double {
        get { self[MenuScaleKey.self] }
        set { self[MenuScaleKey.self] = newValue }
    }
}

struct AppearancePicker: View {
    @Binding var preference: AppearancePreference

    var body: some View {
        Picker("Appearance", selection: $preference) {
            ForEach(AppearancePreference.allCases) { option in
                Text(option.title).tag(option)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel("Appearance")
    }
}
#endif
