import Foundation
import SwiftUI

/// App 内语言：跟随系统 + 15 种语言
enum AppLanguage: String, CaseIterable, Identifiable {
    case system = ""
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case en = "en"
    case ja = "ja"
    case ko = "ko"
    case fr = "fr"
    case de = "de"
    case es = "es"
    case pt = "pt"
    case ru = "ru"
    case it = "it"
    case ar = "ar"
    case th = "th"
    case vi = "vi"
    case ind = "id"

    var id: String { rawValue }

    /// 语言自己的名字（不翻译）
    var nativeName: String {
        switch self {
        case .system: return L("跟随系统")
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .en: return "English"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .fr: return "Français"
        case .de: return "Deutsch"
        case .es: return "Español"
        case .pt: return "Português"
        case .ru: return "Русский"
        case .it: return "Italiano"
        case .ar: return "العربية"
        case .th: return "ไทย"
        case .vi: return "Tiếng Việt"
        case .ind: return "Bahasa Indonesia"
        }
    }
}

enum L10n {
    /// 当前实际使用的语言代码（zh-Hans / zh-Hant / en / …）
    static var code: String = resolve("")

    /// 翻译表里每一列对应的语言（简体中文是原文，不在表里）
    static let columns: [String] = ["zh-Hant", "en", "ja", "ko", "fr", "de", "es", "pt", "ru", "it", "ar", "th", "vi", "id"]
    private static let index: [String: Int] = {
        var d: [String: Int] = [:]
        for (i, c) in columns.enumerated() { d[c] = i }
        return d
    }()

    /// 设置值（"" = 跟随系统）→ 实际语言代码
    static func resolve(_ setting: String) -> String {
        if !setting.isEmpty { return setting }
        for raw in Locale.preferredLanguages {
            let l = raw.lowercased()
            if l.hasPrefix("zh") {
                if l.contains("hant") || l.contains("-tw") || l.contains("-hk") || l.contains("-mo") { return "zh-Hant" }
                return "zh-Hans"
            }
            let base = String(l.prefix(while: { $0 != "-" && $0 != "_" }))
            if base == "in" { return "id" }   // 旧的印尼语代码
            if index[base] != nil { return base }
        }
        return "en"
    }

    static func apply(_ setting: String) { code = resolve(setting) }

    static var isRTL: Bool { code == "ar" }

    /// 日期格式等用的 Locale
    static var locale: Locale { Locale(identifier: code) }

    static func lookup(_ zh: String) -> String {
        let c = code
        if c == "zh-Hans" { return zh }
        guard let i = index[c], let row = L10nTable.table[zh] else { return zh }
        if i < row.count, !row[i].isEmpty { return row[i] }
        // 新加的文字还没有这门语言：用英文
        if row.count > 1, !row[1].isEmpty { return row[1] }
        return zh
    }
}

/// 界面文字翻译：参数是简体中文原文
func L(_ zh: String) -> String { L10n.lookup(zh) }

/// 带参数的翻译，例如 LF("超分 %@→%@", a, b)。参数一律先转成字符串再传。
func LF(_ zh: String, _ args: String...) -> String {
    let f = L10n.lookup(zh)
    var out = ""
    var rest = Substring(f)
    var i = 0
    // 只处理 %@（按顺序替换），避免 String(format:) 在参数不匹配时崩溃
    while let r = rest.range(of: "%@") {
        out.append(contentsOf: rest[..<r.lowerBound])
        out.append(i < args.count ? args[i] : "")
        i += 1
        rest = rest[r.upperBound...]
    }
    out.append(contentsOf: rest)
    return out
}
