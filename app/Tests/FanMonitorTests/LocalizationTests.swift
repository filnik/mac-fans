import Foundation
import Testing
@testable import FanMonitor

/// The string catalog as the app ships it: every key in English, Italian, French and German.
struct LocalizationTests {
    static let languages = ["it", "fr", "de"]

    /// Key, then for each language its texts: the plain one, or every plural form.
    struct Entry {
        var key: String
        var texts: [String: [String]]
    }

    static let entries: [Entry] = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FanMonitor/Localizable.xcstrings")
        let json = try! JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let strings = json["strings"] as! [String: [String: Any]]
        return strings.compactMap { key, entry in
            guard entry["shouldTranslate"] as? Bool != false, entry["extractionState"] as? String != "stale" else { return nil }
            let localizations = entry["localizations"] as? [String: [String: Any]] ?? [:]
            var texts: [String: [String]] = [:]
            for language in ["en"] + languages {
                guard let localization = localizations[language] else { continue }
                texts[language] = expand(localization)
            }
            if texts["en"] == nil { texts["en"] = [key] }
            return Entry(key: key, texts: texts)
        }
    }()

    /// The texts of one localization, with each plural substitution written out in all its forms.
    static func expand(_ localization: [String: Any]) -> [String] {
        if let plural = (localization["variations"] as? [String: Any])?["plural"] as? [String: [String: Any]] {
            return plural.values.flatMap { expand($0) }
        }
        guard let value = (localization["stringUnit"] as? [String: Any])?["value"] as? String else { return [] }
        let substitutions = localization["substitutions"] as? [String: [String: Any]] ?? [:]
        var texts = [value]
        for (name, substitution) in substitutions {
            let argument = substitution["argNum"] as! Int, spec = substitution["formatSpecifier"] as! String
            let forms = ((substitution["variations"] as? [String: Any])?["plural"] as? [String: [String: Any]] ?? [:])
                .values.compactMap { ($0["stringUnit"] as? [String: Any])?["value"] as? String }
            texts = texts.flatMap { text in
                forms.map { form in
                    text.replacingOccurrences(of: "%\(argument)$#@\(name)@", with: form.replacingOccurrences(of: "%arg", with: "%\(argument)$\(spec)"))
                }
            }
        }
        return texts
    }

    /// The arguments a text formats, by position and type; %% is a plain percent sign.
    static func arguments(_ text: String) -> [String] {
        let pattern = try! NSRegularExpression(pattern: #"%(?:(\d+)\$)?(lld|ld|d|@|f|%)"#)
        var next = 1
        var found: [String] = []
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            let kind = String(text[Range(match.range(at: 2), in: text)!])
            if kind == "%" { continue }
            let index = Range(match.range(at: 1), in: text).map { Int(text[$0])! } ?? next
            next = index + 1
            found.append("\(index):\(kind)")
        }
        return found.sorted()
    }

    @Test func `every key has Italian and French and German and none is empty`() {
        #expect(Self.entries.count > 300)
        for entry in Self.entries {
            for language in Self.languages {
                let texts = entry.texts[language] ?? []
                #expect(!texts.isEmpty, "\(entry.key) has no \(language)")
                #expect(!texts.contains { $0.trimmingCharacters(in: .whitespaces).isEmpty }, "\(entry.key) is empty in \(language)")
            }
        }
    }

    @Test func `no translation calls max cooling an emergency`() {
        for entry in Self.entries {
            for (language, texts) in entry.texts {
                for text in texts {
                    for word in ["Emergency", "Emergenza", "Urgence", "Notfall"] {
                        #expect(text.range(of: word, options: .caseInsensitive) == nil, "\(entry.key) in \(language): \(text)")
                    }
                }
            }
        }
    }

    @Test func `every language formats the same arguments as English`() {
        for entry in Self.entries {
            let english = Self.arguments(entry.texts["en"]!.first!)
            for (language, texts) in entry.texts {
                for text in texts {
                    #expect(Self.arguments(text) == english, "\(entry.key) in \(language): \(text)")
                }
            }
        }
    }

    /// Apple's own words, from BatteryUI.loctable of System Settings › Battery (macOS 26.5: ENERGY_MODE_AUTO, _ECO, _PRO).
    @Test func appleEnergyModeLabels() {
        for (key, labels) in [("Automatic", ["Automatica", "Automatique", "Automatisch"]),
                              ("Low Power", ["Risparmio energetico", "Économie d’énergie", "Leistung reduzieren"]),
                              ("High Power", ["Prestazioni elevate", "Performance", "Hohe Leistung"])] {
            let entry = Self.entries.first { $0.key == key }
            for (language, label) in zip(Self.languages, labels) {
                #expect(entry?.texts[language] == [label])
            }
        }
        // The sentences that name the mode use the same word: "modalità energetica" is feminine.
        let naming = Self.entries.filter { $0.key.contains("Automatic") }.flatMap { $0.texts["it"] ?? [] }
        #expect(naming.filter { $0.contains("Automatico") } == [])
    }

    @Test func `each language choice maps to its AppleLanguages and back`() {
        #expect(AppLanguage.system.appleLanguages == nil)
        #expect(AppLanguage.english.appleLanguages == ["en"])
        #expect(AppLanguage.italian.appleLanguages == ["it"])
        #expect(AppLanguage.french.appleLanguages == ["fr"])
        #expect(AppLanguage.german.appleLanguages == ["de"])
        for language in AppLanguage.allCases {
            #expect(AppLanguage(appleLanguages: language.appleLanguages) == language)
        }
        #expect(AppLanguage(appleLanguages: ["de-CH", "en"]) == .german)
        #expect(AppLanguage(appleLanguages: ["es", "it"]) == .system)
        #expect(AppLanguage(appleLanguages: []) == .system)
    }

    @Test func `the choice is stored in the app's own defaults and System removes it`() throws {
        let suite = "dev.neednerd.fanmonitor.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(AppLanguage.stored(in: defaults, domain: suite) == .system)
        AppLanguage.french.store(in: defaults)
        #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["fr"])
        #expect(AppLanguage.stored(in: defaults, domain: suite) == .french)
        AppLanguage.system.store(in: defaults)
        #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] == nil)
        #expect(AppLanguage.stored(in: defaults, domain: suite) == .system)
    }

    @Test func `the language names are in their own language and the format follows English in tests`() {
        #expect(AppLanguage.allCases.dropFirst().map(\.name) == ["English", "Italiano", "Français", "Deutsch"])
        #expect(Format.locale == Format.english)
        #expect(Format.memory(bytes: 3 * 1_073_741_824, Format.english) == "3.0 GB")
    }
}
