import Foundation

/// Interface texts: widget dictionaries from `Strings/<language>.json` (exported from the web widget, native
/// client spec, section 11).
/// Placeholders are `%1$@` and `%1$lld`, as the export writes them.
struct L10n: Sendable {
    /// Widget languages. Apple's `zh` is `zh-Hans`, Serbian is Latin script.
    static let languages: Set<String> = [
        "ar", "bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hi", "hr", "hu", "it", "ja", "ko", "lt", "lv",
        "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sr-Latn", "sv", "uk", "zh-Hans",
    ]

    let language: String
    let locale: Locale
    private let table: [String: Value]
    private let english: [String: Value]

    private enum Value: Sendable {
        case text(String)
        case plural([String: String])
    }

    /// - Parameter preferred: BCP 47 tags in descending priority. The first known language wins, otherwise English.
    init(preferred: [String], bundle: Bundle = .module) {
        language = preferred.lazy.compactMap(Self.match).first ?? "en"
        locale = Locale(identifier: language)
        table = Self.load(language, bundle)
        english = language == "en" ? [:] : Self.load("en", bundle)
    }

    /// Among the widget languages only Arabic is written right to left.
    var isRightToLeft: Bool { language == "ar" }

    /// The widget language for a device tag: `ru-RU` → `ru`, `zh-CN` → `zh-Hans`, `sr` → `sr-Latn`.
    static func match(_ tag: String) -> String? {
        let code = tag.replacingOccurrences(of: "_", with: "-").split(separator: "-").first.map { $0.lowercased() } ?? ""
        switch code {
        case "zh": return "zh-Hans"
        case "sr": return "sr-Latn"
        default: return languages.contains(code) ? code : nil
        }
    }

    func callAsFunction(_ key: String, _ arguments: String...) -> String {
        guard case .text(let format)? = table[key] ?? english[key] else { return key }
        guard !arguments.isEmpty else { return format }
        return String(format: format, locale: locale, arguments: arguments.map { $0 as NSString })
    }

    /// A string with a number: a single one with `%1$lld` or a plural by CLDR category.
    func count(_ key: String, _ count: Int) -> String {
        switch table[key] ?? english[key] {
        case .plural(let forms)?:
            let format = forms[Self.category(count, language)] ?? forms["other"] ?? ""
            return String(format: format, locale: locale, count)
        case .text(let format)?:
            return String(format: format, locale: locale, count)
        case nil:
            return key
        }
    }

    private static func load(_ language: String, _ bundle: Bundle) -> [String: Value] {
        guard let url = bundle.url(forResource: language, withExtension: "json", subdirectory: "Strings"),
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return json.compactMapValues { value in
            if let text = value as? String { return .text(text) }
            return (value as? [String: String]).map(Value.plural)
        }
    }

    /// CLDR category for an integer. Widget languages only; other rules are not needed.
    static func category(_ n: Int, _ language: String) -> String {
        let n = abs(n), d = n % 10, h = n % 100
        switch language {
        case "ja", "ko", "zh-Hans":
            return "other"
        case "fr", "hi", "pt":
            return n <= 1 ? "one" : "other"
        case "ru", "uk":
            if d == 1, h != 11 { return "one" }
            return (2...4).contains(d) && !(12...14).contains(h) ? "few" : "many"
        case "pl":
            if n == 1 { return "one" }
            return (2...4).contains(d) && !(12...14).contains(h) ? "few" : "many"
        case "cs", "sk":
            return n == 1 ? "one" : (2...4).contains(n) ? "few" : "other"
        case "hr", "sr-Latn":
            if d == 1, h != 11 { return "one" }
            return (2...4).contains(d) && !(12...14).contains(h) ? "few" : "other"
        case "sl":
            return h == 1 ? "one" : h == 2 ? "two" : (3...4).contains(h) ? "few" : "other"
        case "lt":
            if (11...19).contains(h) { return "other" }
            return d == 1 ? "one" : (2...9).contains(d) ? "few" : "other"
        case "lv":
            if d == 0 || (11...19).contains(h) { return "zero" }
            return d == 1 ? "one" : "other"
        case "ro":
            if n == 1 { return "one" }
            return n == 0 || (1...19).contains(h) ? "few" : "other"
        case "ar":
            switch n {
            case 0: return "zero"
            case 1: return "one"
            case 2: return "two"
            default: return (3...10).contains(h) ? "few" : (11...99).contains(h) ? "many" : "other"
            }
        default:
            return n == 1 ? "one" : "other"
        }
    }
}

// MARK: Dates

extension L10n {
    func clock(_ date: Date) -> String { format(date) { ($0.timeStyle, $0.dateStyle) = (.short, .none) } }
    func day(_ date: Date) -> String { format(date) { ($0.dateStyle, $0.timeStyle) = (.medium, .none) } }

    private func format(_ date: Date, _ setup: (DateFormatter) -> Void) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        setup(formatter)
        return formatter.string(from: date)
    }

    /// Time of a list row: today — clock time, yesterday — the word, within a week — weekday, earlier — date.
    func age(_ date: Date) -> String {
        switch ConversationRow.age(of: date) {
        case .justNow: self("time.justNow")
        case .time: clock(date)
        case .yesterday: self("time.yesterday")
        case .weekday: format(date) { $0.setLocalizedDateFormatFromTemplate("EEE") }
        case .date: format(date) { $0.setLocalizedDateFormatFromTemplate("dMMM") }
        }
    }

    /// "We usually reply in…" for the Portal value; unknown value — no line.
    func replyTime(_ value: String?) -> String? {
        guard let value else { return nil }
        let text = self("home.replyTime.\(value.lowercased())")
        return text.hasPrefix("home.") ? nil : self("home.replyTime", text)
    }

    /// "We'll be back tomorrow at 10:00": within a week as a weekday, further out as a date.
    func backAt(_ date: Date) -> String {
        guard date.timeIntervalSinceNow < 6 * 24 * 3600 else { return self("presence.backAt.date", day(date)) }
        // The system writes "Tomorrow" with a capital, and here it is mid-sentence. A weekday comes as the language
        // writes it: "Wednesday", "Mittwoch", "среда".
        let relative = Calendar.current.isDateInToday(date) || Calendar.current.isDateInTomorrow(date)
        let name = relative
            ? format(date) { ($0.dateStyle, $0.doesRelativeDateFormatting) = (.medium, true) }.lowercased(with: locale)
            : format(date) { $0.setLocalizedDateFormatFromTemplate("EEEE") }
        return self("presence.backAt.day", name, clock(date))
    }
}
