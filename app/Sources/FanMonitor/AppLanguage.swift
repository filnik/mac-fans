import AppKit
import Observation

/// The language of the app, chosen in Settings. macOS reads `AppleLanguages` from the app's own defaults at launch,
/// the same key its per-app language in System Settings › General › Language & Region writes.
enum AppLanguage: String, CaseIterable, Sendable {
    case system, english = "en", italian = "it", french = "fr", german = "de"

    static let defaultsKey = "AppleLanguages"

    /// What the app's defaults hold for the choice: nil removes the key, and the Mac's languages apply.
    var appleLanguages: [String]? { self == .system ? nil : [rawValue] }

    /// The first language of the list decides; one the app doesn't speak counts as System.
    init(appleLanguages: [String]?) {
        let code = appleLanguages?.first.map { Locale.Language(identifier: $0).languageCode?.identifier ?? $0 }
        self = Self.allCases.first { $0 != .system && $0.rawValue == code } ?? .system
    }

    /// Each language in its own words; System in the language the app runs in.
    var name: String {
        switch self {
        case .system: String(localized: "System", comment: "Language choice: the Mac's own languages")
        case .english: "English"
        case .italian: "Italiano"
        case .french: "Français"
        case .german: "Deutsch"
        }
    }

    /// Only the app's own domain: `UserDefaults.standard` would also answer with the Mac's languages.
    static func stored(in defaults: UserDefaults = .standard, domain: String? = Bundle.main.bundleIdentifier) -> AppLanguage {
        AppLanguage(appleLanguages: domain.flatMap { defaults.persistentDomain(forName: $0)?[defaultsKey] as? [String] })
    }

    func store(in defaults: UserDefaults = .standard) {
        if let appleLanguages { defaults.set(appleLanguages, forKey: Self.defaultsKey) } else { defaults.removeObject(forKey: Self.defaultsKey) }
    }
}

/// The Language row of Settings.
struct LanguageSetting: Sendable, Equatable {
    var choice = AppLanguage.system
    /// The new copy of the app did not start: this one keeps running in the old language.
    var failed = false
    var busy = false
}

/// Saves the choice and starts a new copy of the app, which reads it at launch; this copy quits only once the new
/// one has finished launching, so a failed restart leaves the app running.
@MainActor
@Observable
final class LanguageController {
    private(set) var setting = LanguageSetting(choice: AppLanguage.stored())

    func select(_ language: AppLanguage) {
        guard language != setting.choice, !setting.busy else { return }
        language.store()
        setting = LanguageSetting(choice: language, busy: true)
        guard Bundle.main.bundleIdentifier != nil else { return fail() }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = [SingleInstance.replacingArgument]  // else the new copy would give way to this one
        configuration.activates = false
        configuration.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { [weak self] app, _ in
            Task { @MainActor [weak self] in await self?.handOver(to: app) }
        }
    }

    private func handOver(to app: NSRunningApplication?) async {
        guard let app else { return fail() }
        let deadline = ContinuousClock.now + .seconds(15)
        while !app.isFinishedLaunching, !app.isTerminated, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard app.isFinishedLaunching, !app.isTerminated else {
            if !app.isTerminated { app.forceTerminate() }
            return fail()
        }
        NSApp.terminate(nil)
    }

    private func fail() {
        setting.busy = false
        setting.failed = true
    }
}
