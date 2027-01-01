import Foundation
import Observation

/// The app's language: English, Russian or Ukrainian. The English sentence is the key;
/// `Resources/strings.json` has the other two. A sentence missing there is shown in English.
/// The same rules as on Windows (`windows/core/src/language.rs`).
///
/// The choice is kept where macOS keeps an app's own language (`AppleLanguages` among the app's
/// settings), so Settings here and System Settings → Language & Region are one switch, and the system's
/// own menus, panels and permission questions follow it from the next launch.
@Observable public final class AppLanguage {
    public static let shared = AppLanguage()
    public static let codes = ["en", "ru", "uk"]
    private static let key = "AppleLanguages"

    /// The language in use. A view that calls `tr` is drawn again when it changes.
    public private(set) var code: String
    @ObservationIgnored private let table: [String: [String: String]]

    private init() {
        table = Bundle.main.url(forResource: "strings", withExtension: "json").map(Self.read) ?? [:]
        code = Self.pick(from: Self.preferred)
    }

    public static func read(_ file: URL) -> [String: [String: String]] {
        (try? JSONDecoder().decode([String: [String: String]].self, from: Data(contentsOf: file))) ?? [:]
    }

    /// The first of the person's languages the app speaks, or English.
    public static func pick(from preferred: [String]) -> String {
        preferred.lazy.map { String($0.prefix { $0 != "-" && $0 != "_" }) }.first(where: codes.contains) ?? "en"
    }

    /// The app's own list if there is one, or the Mac's.
    private static var preferred: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }

    /// The language chosen for this app; nil: the same as macOS.
    public var chosen: String? {
        get {
            _ = code
            let own = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0)?[Self.key] }
            return (own as? [String]).map(Self.pick)
        }
        set {
            if let newValue { UserDefaults.standard.set([newValue], forKey: Self.key) }
            else { UserDefaults.standard.removeObject(forKey: Self.key) }
            code = Self.pick(from: Self.preferred)
        }
    }

    /// The Mac's own (its region, 12 or 24 hours) when it speaks the same language.
    public var locale: Locale {
        Locale.current.language.languageCode?.identifier == code ? .current : Locale(identifier: code)
    }

    fileprivate func sentence(_ english: String) -> String { table[english]?[code] ?? english }

    /// `{}` is filled in order, so a translation keeps that order; numbers stand apart from the
    /// words they count ("Файлов: 3"), so there are no plural forms.
    public static func fill(_ sentence: String, _ values: [Any]) -> String {
        let parts = sentence.components(separatedBy: "{}")
        return zip(parts, values.map { "\($0)" } + [""]).map { $0 + $1 }.joined()
    }
}

/// The sentence in the app's language, its `{}` filled in. For what is on the screen: main thread only.
public func tr(_ english: String, _ values: Any...) -> String {
    let sentence = AppLanguage.shared.sentence(english)
    return values.isEmpty ? sentence : AppLanguage.fill(sentence, values)
}
