import Foundation
import CoreFoundation

/// Names in old ZIP archives (no UTF-8 flag, no Unicode path field) are stored in the code page of the system that
/// made them. This picks the most likely one from the raw name bytes (G-A2.29, G-A9.35, G-A10.34). Our own scoring:
/// every candidate must decode every name, and names that read as words in one script score higher than names full
/// of box-drawing, control or half-width characters.
public enum NameEncoding {
    public struct Candidate: Hashable, Sendable {
        public let id: String          // stable key for settings, e.g. "cp437"
        public let label: String
        let cf: CFStringEncodings?
        let builtin: String.Encoding?

        public var encoding: String.Encoding {
            if let builtin { return builtin }
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cf!.rawValue)))
        }
    }

    /// Code pages old ZIP tools used, most common first. Windows Explorer and old WinZip use the DOS (OEM) code page.
    public static let candidates: [Candidate] = [
        Candidate(id: "utf8", label: L("Unicode (UTF-8)"), cf: nil, builtin: .utf8),
        Candidate(id: "cp437", label: L("Western (DOS, code page 437)"), cf: .dosLatinUS, builtin: nil),
        Candidate(id: "cp850", label: L("Western European (DOS, code page 850)"), cf: .dosLatin1, builtin: nil),
        Candidate(id: "cp1252", label: L("Western (Windows 1252)"), cf: nil, builtin: .windowsCP1252),
        Candidate(id: "cp866", label: L("Cyrillic (DOS, code page 866)"), cf: .dosRussian, builtin: nil),
        Candidate(id: "cp1251", label: L("Cyrillic (Windows 1251)"), cf: nil, builtin: .windowsCP1251),
        Candidate(id: "cp852", label: L("Central European (DOS, code page 852)"), cf: .dosLatin2, builtin: nil),
        Candidate(id: "cp1250", label: L("Central European (Windows 1250)"), cf: nil, builtin: .windowsCP1250),
        Candidate(id: "cp737", label: L("Greek (DOS, code page 737)"), cf: .dosGreek, builtin: nil),
        Candidate(id: "cp857", label: L("Turkish (DOS, code page 857)"), cf: .dosTurkish, builtin: nil),
        Candidate(id: "cp862", label: L("Hebrew (DOS, code page 862)"), cf: .dosHebrew, builtin: nil),
        Candidate(id: "cp864", label: L("Arabic (DOS, code page 864)"), cf: .dosArabic, builtin: nil),
        Candidate(id: "cp1256", label: L("Arabic (Windows 1256)"), cf: .windowsArabic, builtin: nil),
        Candidate(id: "shiftjis", label: L("Japanese (Shift JIS)"), cf: .dosJapanese, builtin: nil),
        Candidate(id: "gbk", label: L("Simplified Chinese (GBK)"), cf: .dosChineseSimplif, builtin: nil),
        Candidate(id: "big5", label: L("Traditional Chinese (Big 5)"), cf: .dosChineseTrad, builtin: nil),
        Candidate(id: "euckr", label: L("Korean (code page 949)"), cf: .dosKorean, builtin: nil),
        Candidate(id: "cp874", label: L("Thai (code page 874)"), cf: .dosThai, builtin: nil),
    ]

    public static func candidate(id: String) -> Candidate? { candidates.first { $0.id == id } }

    public static func decode(_ bytes: Data, with c: Candidate) -> String? {
        String(data: bytes, encoding: c.encoding)
    }

    public struct Guess: Sendable {
        public var best: Candidate
        /// 0…1: how far the best candidate is ahead of the next one, and how clean its names read.
        public var confidence: Double
        public var ranking: [(Candidate, Double)]
    }

    /// Picks an encoding for `names` (raw bytes of every name that isn't valid UTF-8 or ASCII). `languages` are the
    /// user's preferred languages (Locale.preferredLanguages), which break ties toward their own script.
    public static func guess(_ names: [Data], languages: [String] = Locale.preferredLanguages) -> Guess {
        let utf8 = candidates[0]
        if names.allSatisfy({ String(data: $0, encoding: .utf8) != nil }) {
            return Guess(best: utf8, confidence: 1, ranking: [(utf8, 1)])
        }
        let prefs = Set(languages.map { String($0.prefix(2)) })
        var scored: [(Candidate, Double)] = []
        for c in candidates.dropFirst() {
            var total = 0.0, chars = 0
            var ok = true
            for n in names {
                guard let s = decode(n, with: c) else { ok = false; break }
                let (score, count) = plausibility(s)
                total += score; chars += count
            }
            guard ok, chars > 0 else { continue }
            var score = total / Double(chars)
            if prefs.contains(where: { languageMatches($0, c.id) }) { score += 0.08 }
            scored.append((c, score))
        }
        scored.sort { $0.1 > $1.1 }
        guard let top = scored.first else {
            return Guess(best: candidate(id: "cp437")!, confidence: 0, ranking: [])
        }
        let second = scored.dropFirst().first?.1 ?? 0
        let lead = max(0, top.1 - second)
        let confidence = min(1, max(0, top.1) * 0.6 + min(lead * 4, 0.4))
        return Guess(best: top.0, confidence: confidence, ranking: scored)
    }

    /// Score per non-ASCII character: letters of one script are good; symbols, box drawing, control and half-width
    /// forms are what a wrong code page produces.
    static func plausibility(_ s: String) -> (Double, Int) {
        var score = 0.0, count = 0
        var scripts = Set<String>()
        for u in s.unicodeScalars where u.value >= 0x80 {
            count += 1
            let v = u.value
            switch v {
            case 0x00C0...0x024F: score += 1; scripts.insert("latin")
            case 0x0370...0x03FF: score += 1; scripts.insert("greek")
            case 0x0400...0x04FF: score += 1; scripts.insert("cyrillic")
            case 0x0590...0x05FF: score += 1; scripts.insert("hebrew")
            case 0x0600...0x06FF: score += 1; scripts.insert("arabic")
            case 0x0E00...0x0E7F: score += 1; scripts.insert("thai")
            case 0x3040...0x30FF: score += 1.2; scripts.insert("kana")
            case 0x4E00...0x9FFF: score += 1.1; scripts.insert("han")
            case 0xAC00...0xD7AF: score += 1.2; scripts.insert("hangul")
            case 0x3000...0x303F, 0xFF01...0xFF5E: score += 0.6
            case 0xFF61...0xFF9F: score -= 0.5                 // half-width katakana: rare in names
            case 0x2500...0x259F: score -= 1                   // box drawing and blocks: DOS art, not names
            case 0x0080...0x009F: score -= 2                   // C1 controls
            case 0x00A0...0x00BF: score -= 0.3                 // symbols such as ¤ ¦ § « ®
            case 0xE000...0xF8FF: score -= 2                   // private use
            default: score += 0.1
            }
        }
        // One script per name is normal; Latin with one other script (e.g. Han + Kana) is fine; more is noise.
        let mixed = scripts.subtracting(["latin"]).count
        if mixed > 1 && !(scripts.isSubset(of: ["han", "kana", "latin"])) { score -= Double(count) * 0.3 }
        return (score, count)
    }

    static func languageMatches(_ lang: String, _ id: String) -> Bool {
        switch lang {
        case "ja": return id == "shiftjis"
        case "zh": return id == "gbk" || id == "big5"
        case "ko": return id == "euckr"
        case "ru", "uk", "be", "bg", "sr": return id == "cp866" || id == "cp1251"
        case "pl", "cs", "sk", "hu", "hr", "sl", "ro": return id == "cp852" || id == "cp1250"
        case "el": return id == "cp737"
        case "tr": return id == "cp857"
        case "he": return id == "cp862"
        case "ar", "fa", "ur": return id == "cp864" || id == "cp1256"
        case "th": return id == "cp874"
        default: return id == "cp437" || id == "cp850" || id == "cp1252"
        }
    }
}
