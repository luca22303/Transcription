import Foundation

// Clean-up of recognized text before it is written (port of textfix.py).
//
// * Legal citations in the usual German notation:
//   "Paragraf 823 Absatz 1 Satz 2 BGB" -> "§ 823 Abs. 1 S. 2 BGB",
//   "Paragrafen 823 und 826" -> "§§ 823 und 826",
//   "Artikel 20 Absatz 3 Grundgesetz" -> "Art. 20 Abs. 3 GG".
// * Corrections the user saved in the app ("Eigen Wert" -> "Eigenwert"),
//   stored in <Vorlesungen>/.korrekturen.json and applied to every new text.

private let numberWords: [String: String] = [
    "eins": "1", "zwei": "2", "drei": "3", "vier": "4", "fünf": "5", "sechs": "6",
    "sieben": "7", "acht": "8", "neun": "9", "zehn": "10", "elf": "11", "zwölf": "12",
]
private let ordinals: [String: String] = ["erste": "1", "zweite": "2", "dritte": "3", "vierte": "4", "fünfte": "5"]
private let parts: [String: String] = [
    "absatz": "Abs.", "abs.": "Abs.", "satz": "S.", "s.": "S.", "nummer": "Nr.", "nr.": "Nr.",
    "halbsatz": "Hs.", "hs.": "Hs.", "alternative": "Alt.", "alt.": "Alt.",
    "variante": "Var.", "var.": "Var.", "buchstabe": "lit.", "lit.": "lit.",
]
// Spelling as Whisper tends to write it -> correct abbreviation (ordered).
private let lawList: [(String, String)] = [
    ("BGB", "BGB"), ("STGB", "StGB"), ("GG", "GG"), ("ZPO", "ZPO"), ("STPO", "StPO"), ("HGB", "HGB"),
    ("VWGO", "VwGO"), ("VWVFG", "VwVfG"), ("GMBHG", "GmbHG"), ("AKTG", "AktG"), ("EGBGB", "EGBGB"),
    ("BVERFGG", "BVerfGG"), ("OWIG", "OWiG"), ("BAUGB", "BauGB"), ("BIMSCHG", "BImSchG"),
    ("INSO", "InsO"), ("UWG", "UWG"), ("AGG", "AGG"), ("AEUV", "AEUV"), ("EUV", "EUV"), ("EMRK", "EMRK"),
    ("DSGVO", "DSGVO"), ("GVG", "GVG"), ("FAMFG", "FamFG"), ("ZVG", "ZVG"), ("PRODHAFTG", "ProdHaftG"),
    ("STVG", "StVG"), ("STVO", "StVO"), ("WEG", "WEG"), ("BDSG", "BDSG"), ("AO", "AO"), ("SGB", "SGB"),
    ("VVG", "VVG"), ("ARBGG", "ArbGG"), ("KSCHG", "KSchG"), ("TZBFG", "TzBfG"), ("BETRVG", "BetrVG"),
    ("BVERFG", "BVerfG"), ("BGH", "BGH"), ("BVERWG", "BVerwG"), ("EUGH", "EuGH"), ("BAG", "BAG"),
]
private let laws = Dictionary(uniqueKeysWithValues: lawList)
private let lawNames: [(String, String)] = [
    (#"(?:des\s+)?Bürgerlichen\s+Gesetzbuch(?:e?s)?|Bürgerliche[sn]?\s+Gesetzbuch"#, "BGB"),
    (#"(?:des\s+)?Grundgesetz(?:e?s)?"#, "GG"),
    (#"(?:des\s+)?Strafgesetzbuch(?:e?s)?"#, "StGB"),
    (#"(?:der\s+)?Strafprozessordnung"#, "StPO"),
    (#"(?:der\s+)?Zivilprozessordnung"#, "ZPO"),
    (#"(?:des\s+)?Handelsgesetzbuch(?:e?s)?"#, "HGB"),
    (#"(?:der\s+)?Verwaltungsgerichtsordnung"#, "VwGO"),
    (#"(?:des\s+)?Verwaltungsverfahrensgesetz(?:e?s)?"#, "VwVfG"),
]
private let lawNameRegexes = lawNames.map { (Regex($0.0), $0.1) }

private let headRx = Regex(#"(?<![\w§])(Paragra(?:f|ph)(?:en|s)?|§§?|Artikeln?|Art\.)\s*(?=\d)"#, caseInsensitive: true)
private let unitRx = Regex(#"(\d+)(?:\s?([a-z])(?![\wäöüß.]))?"#, caseInsensitive: true)
private let num = #"(\d+|eins|zwei|drei|vier|fünf|sechs|sieben|acht|neun|zehn|elf|zwölf)(?![\wäöüß])"#
private let partRx = Regex(
    #",?\s+(Absatz|Abs\.|Satz|S\.|Nummer|Nr\.|Halbsatz|Hs\.|Alternative|Alt\.|Variante|Var\.)\s+"# + num
        + #"|,?\s+(Buchstabe|lit\.)\s+([a-z])(?![\wäöüß])"#
        + #"|,?\s+(erste|zweite|dritte|vierte|fünfte)n?\s+(Alternative|Variante|Halbsatz)"#,
    caseInsensitive: true)
private let followingRx = Regex(#"\s*(?:\bff\.?|\bf\.(?!\w)|\s+folgende(?:n)?\b)"#, caseInsensitive: true)
private let listRx = Regex(#"(\s*,\s*|\s+(?:und|oder|bis)\s+)(?=\d)"#, caseInsensitive: true)
private let lawRx = Regex(
    #"\s+(?:("# + lawNames.map(\.0).joined(separator: "|") + #")|((?:[A-Za-z]\.){2,}|[A-Za-z]{2,12}))(?![\wäöüß])"#)
private let ivmRx = Regex(#"\s+(?:in\s+Verbindung\s+mit|i\.\s?V\.\s?m\.?)\s+(?=(?:Paragra|§|Art|\d))"#, caseInsensitive: true)
private let smallNumberRx = Regex(#"\d+(?!\w)"#)
// Upper-case spellings of mixed-case abbreviations anywhere: "STGB" -> "StGB".
private let caseRx = Regex(#"\b("# + lawList.filter { $0.0 != $0.1 }.map(\.0).joined(separator: "|") + #")\b"#)
private let sectionDigitRx = Regex(#"§(?=\d)"#)

/// Python's str.islower(): has cased characters and none of them upper case.
private func isLowercaseWord(_ s: String) -> Bool {
    var cased = false
    for ch in s where ch.isCased {
        cased = true
        if ch.isUppercase { return false }
    }
    return cased
}

private func law(_ m: NSTextCheckingResult, _ text: NSString) -> String? {
    if let name = m.group(1, in: text) {
        for (rx, abbr) in lawNameRegexes where rx.fullMatch(name) { return abbr }
    }
    let token = m.group(2, in: text) ?? ""
    if isLowercaseWord(token) { return nil }  // "weg", "ao" are ordinary words
    return laws[token.replacingOccurrences(of: ".", with: "").uppercased()]
}

/// Parse one citation starting at `pos` (after the head).
/// Returns (citation, end, law found after it).
private func citation(_ text: NSString, _ start: Int, _ head: String) -> (String?, Int, String?) {
    var pos = start
    var units: [String] = []
    let lowerHead = head.lowercased()
    var plural = ["paragrafen", "paragraphen", "§§", "artikeln"].contains { lowerHead.hasPrefix($0) }
    while true {
        guard let m = unitRx.match(text, at: pos) else { break }
        var unit = m.group(1, in: text)! + (m.group(2, in: text)?.lowercased() ?? "")
        pos = m.end
        while let p = partRx.match(text, at: pos) {  // Abs. 1 S. 2 Nr. 3 ...
            if let word = p.group(1, in: text) {
                let n = p.group(2, in: text)!
                unit += " \(parts[word.lowercased()]!) \(numberWords[n.lowercased()] ?? n)"
            } else if p.group(3, in: text) != nil {
                unit += " lit. \(p.group(4, in: text)!.lowercased())"
            } else {
                unit += " \(parts[p.group(6, in: text)!.lowercased()]!) \(ordinals[p.group(5, in: text)!.lowercased()]!)"
            }
            pos = p.end
        }
        if let f = followingRx.match(text, at: pos) {
            unit += " ff."
            plural = true
            pos = f.end
        }
        let hasParts = unit.contains(" ")
        var sep: NSTextCheckingResult?
        var joiner = ""
        while true {
            sep = listRx.match(text, at: pos)
            guard let s = sep else { break }
            let word = s.group(1, in: text)!.trimmed
            joiner = word == "," ? ", " : " \(word) "
            // "§ 823 Abs. 1 und 2": a small number after a part continues the part.
            if hasParts, let next = smallNumberRx.match(text, at: s.end),
               let value = Int(next.group(0, in: text)!), value <= 12 {
                unit += joiner + next.group(0, in: text)!
                pos = next.end
                continue
            }
            break
        }
        units.append(unit)
        guard let s = sep else { break }
        units.append(joiner)
        plural = true
        pos = s.end
    }
    if units.isEmpty { return (nil, pos, nil) }
    let isArticle = lowerHead.hasPrefix("art")
    var out = (isArticle ? "Art. " : (plural ? "§§ " : "§ ")) + units.joined()
    var found: String?
    if let l = lawRx.match(text, at: pos), let abbr = law(l, text) {
        out += " " + abbr
        pos = l.end
        found = abbr
    }
    return (out, pos, found)
}

// Whisper often drops the spoken word "Paragraf" and writes just the number
// ("823 Absatz 1", "433 BGB"). A bare number counts as a citation if it is
// followed by "Absatz"/"Abs." or by a law. Not after words like "Seite".
private let bareRx = Regex(#"(?<![\w§.,:/-])(?=\d{1,4}(?!\d|[.,]\d))"#)
private let prevWordRx = Regex(#"(\S+)\s*$"#)
private let notAfter: Set<String> = [
    "kapitel", "seite", "seiten", "s", "folie", "folien", "abschnitt", "nummer", "nr", "randnummer",
    "rn", "rdnr", "zeile", "teil", "band", "fall", "aufgabe", "übung", "jahr", "jahre", "jahren",
    "minute", "minuten", "uhr", "prozent", "euro", "absatz", "abs", "satz", "halbsatz", "hs",
    "alternative", "alt", "variante", "var", "buchstabe", "lit", "artikel", "art", "paragraf",
    "paragraph", "paragrafen", "paragraphen", "§", "§§",
]
// Laws cited by article, not by paragraph.
private let articleLaws: Set<String> = ["GG", "AEUV", "EUV", "EMRK", "DSGVO", "EGBGB"]

/// A citation without "Paragraf" starting at `pos`, or (nil, pos).
private func bareCitation(_ text: NSString, _ pos: Int) -> (String?, Int) {
    let from = max(0, pos - 40)
    let before = text.substring(with: NSRange(location: from, length: pos - from))
    if let m = prevWordRx.firstMatch(before),
       notAfter.contains(m.group(1, in: before as NSString)!.lowercased()
           .trimmingCharacters(in: CharacterSet(charactersIn: ".:,"))) {
        return (nil, pos)
    }
    let (cite, end, found) = citation(text, pos, "§")
    guard var cite, found != nil || cite.contains(" Abs. ") else { return (nil, pos) }
    if found != nil && end < text.length && text.substring(with: NSRange(location: end, length: 1)) == "-" {
        return (nil, pos)  // "2023 BGB-Reform"
    }
    if let found, articleLaws.contains(found), let space = cite.firstIndex(of: " ") {
        cite = "Art. " + cite[cite.index(after: space)...]
    }
    return (cite, end)
}

/// German legal citation style for recognized speech.
public func formatLegal(_ input: String) -> String {
    var text = caseRx.replace(input) { m, ns in laws[m.group(1, in: ns)!]! }
    text = sectionDigitRx.replace(text) { _, _ in "§ " }
    let ns = text as NSString
    var starts = headRx.matches(ns).map { (start: $0.range.location, bare: 0, match: $0) }
    starts += bareRx.matches(ns).map { (start: $0.range.location, bare: 1, match: $0) }
    starts.sort { $0.start != $1.start ? $0.start < $1.start : $0.bare < $1.bare }
    var out = ""
    var pos = 0
    for (start, bare, m) in starts {
        if start < pos { continue }
        let cite: String?, end: Int
        if bare == 1 {
            (cite, end) = bareCitation(ns, start)
        } else {
            (cite, end, _) = citation(ns, m.end, m.group(1, in: ns)!)
        }
        guard let cite else { continue }
        out += ns.substring(with: NSRange(location: pos, length: start - pos))
        out += cite
        pos = end
        if let ivm = ivmRx.match(ns, at: pos) {
            out += " i.V.m. "
            pos = ivm.end
        }
    }
    out += ns.substring(from: pos)
    return out
}

// MARK: - User corrections

/// Replacements the user saved, applied to all future transcripts.
public final class Corrections {
    public let url: URL
    private let lock = NSLock()

    public init(url: URL) { self.url = url }

    /// [{"from", "to"}]
    public func items() -> [[String: String]] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

    private func load() -> [[String: String]] {
        guard let data = try? Data(contentsOf: url), let list = JSON.any(data) as? [Any] else { return [] }
        return list.compactMap { item in
            guard let d = item as? [String: Any], let from = d["from"] as? String, !from.isEmpty else { return nil }
            return ["from": from, "to": Value.string(d["to"])]
        }
    }

    private func save(_ items: [[String: String]]) throws {
        try writeJSON(url, items)
    }

    @discardableResult
    public func add(from source: String, to target: String) throws -> [[String: String]] {
        let source = source.normalizedWhitespace, target = target.normalizedWhitespace
        lock.lock(); defer { lock.unlock() }
        if source.isEmpty || source.lowercased() == target.lowercased() { return load() }
        var items = load().filter { $0["from"]!.lowercased() != source.lowercased() }
        items.append(["from": source, "to": target])
        try save(items)
        return load()
    }

    @discardableResult
    public func remove(_ source: String) throws -> [[String: String]] {
        lock.lock(); defer { lock.unlock() }
        let key = source.trimmed.lowercased()
        try save(load().filter { $0["from"]!.lowercased() != key })
        return load()
    }

    public func apply(_ input: String) -> String {
        var text = input
        for item in items() {
            let words = item["from"]!.split(whereSeparator: { $0.isWhitespace }).map { Regex.escape(String($0)) }
            let rx = Regex(#"(?<![\w])"# + words.joined(separator: #"\s+"#) + #"(?![\w])"#, caseInsensitive: true)
            let to = item["to"]!
            text = rx.replace(text) { _, _ in to }
        }
        return text.normalizedWhitespace
    }
}

public func fixText(_ text: String, corrections: Corrections?, legal: Bool = true) -> String {
    var text = text
    if legal { text = formatLegal(text) }
    if let corrections { text = corrections.apply(text) }
    return text
}
