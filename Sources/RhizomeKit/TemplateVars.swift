import Foundation

/// Template variables in the `#daily-template` — the same rules as the web (`expandTemplateVars`,
/// seeding mode) and the server (`expandTemplateVarsServer`):
/// `<%DATE%>` / `<%DATE:+1%>` / `:-1` / `:tomorrow` / `:yesterday` → the date relative to the day
/// being created, a link when that day exists, else plain text (creating it would seed it in turn,
/// day after day); `<%TIME%>` → local HH:mm; `<%INPUT:…%>` and `<%CURSOR%>` → nothing (no prompt
/// while a day is seeded). Node text is stored HTML, so the markers arrive as `&lt;%…%&gt;`.
public enum TemplateVars {
    private static let regex = try! NSRegularExpression(
        pattern: #"(?:<|&lt;)%\s*(DATE|TIME|CURSOR|INPUT)\s*(?::\s*((?:(?!%(?:>|&gt;)).)*?))?\s*%(?:>|&gt;)"#,
        options: [.caseInsensitive])

    public static func contains(_ html: String) -> Bool {
        regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)) != nil
    }

    /// The `<%INPUT:…%>` questions in `html`, in order (as written, HTML-escaped).
    public static func inputLabels(_ html: String) -> [String] {
        let ns = html as NSString
        return regex.matches(in: html, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard ns.substring(with: m.range(at: 1)).uppercased() == "INPUT" else { return nil }
            return m.range(at: 2).location == NSNotFound ? "" : ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces)
        }
    }

    /// true when `html` has a `<%CURSOR%>` (the caret goes to that bullet after inserting)
    public static func hasCursor(_ html: String) -> Bool {
        let ns = html as NSString
        return regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
            .contains { ns.substring(with: $0.range(at: 1)).uppercased() == "CURSOR" }
    }

    /// A stored-HTML label as plain text, for showing the question
    public static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
    }

    /// - Parameters:
    ///   - baseISO: the day being created, `yyyy-MM-dd` (inserting a `#template`: today)
    ///   - inputs: answers to `<%INPUT:…%>` by label (plain text; escaped here) — nil or a missing
    ///     label leaves it empty
    ///   - dayID: looks up an existing journal day by its `cd`
    public static func expand(_ html: String, baseISO: String, now: Date = Date(),
                              calendar: Calendar = .current, inputs: [String: String]? = nil,
                              dayID: (String) -> String?) -> String {
        let ns = html as NSString
        var out = ""
        var last = 0
        for m in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            last = m.range.location + m.range.length
            let kind = ns.substring(with: m.range(at: 1)).uppercased()
            let arg = m.range(at: 2).location == NSNotFound ? "" : ns.substring(with: m.range(at: 2))
            switch kind {
            case "TIME":
                let c = calendar.dateComponents([.hour, .minute], from: now)
                out += String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
            case "DATE":
                guard let iso = shifted(baseISO, by: arg) else { break }
                let label = roamLabel(iso).replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;")
                if let id = dayID(iso) { out += "<a href=\"#/n/\(id)\" rel=\"noopener\">\(label)</a>" } else { out += label }
            case "INPUT":
                let label = arg.trimmingCharacters(in: .whitespaces)
                if let a = inputs?[label] {
                    out += a.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                        .replacingOccurrences(of: ">", with: "&gt;")
                }
            default: break   // CURSOR
            }
        }
        out += ns.substring(from: last)
        return out
    }

    /// `yyyy-MM-dd` shifted by a DATE argument (gregorian, so the year rolls over correctly)
    static func shifted(_ iso: String, by arg: String) -> String? {
        let a = arg.trimmingCharacters(in: .whitespaces).lowercased()
        let shift: Int
        if a == "tomorrow" { shift = 1 } else if a == "yesterday" { shift = -1 }
        else if a.range(of: #"^[+-]\d+$"#, options: .regularExpression) != nil { shift = Int(a) ?? 0 }
        else { shift = 0 }
        let p = iso.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        guard let base = cal.date(from: DateComponents(year: p[0], month: p[1], day: p[2], hour: 12)),
              let d = cal.date(byAdding: .day, value: shift, to: base) else { return nil }
        let c = cal.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    /// "December 31st, 2026" — the journal's day title
    static func roamLabel(_ iso: String) -> String {
        let p = iso.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3, (1...12).contains(p[1]) else { return iso }
        let months = ["January", "February", "March", "April", "May", "June", "July", "August",
                      "September", "October", "November", "December"]
        let d = p[2]
        let suf = (11...13).contains(d % 100) ? "th" : [1: "st", 2: "nd", 3: "rd"][d % 10] ?? "th"
        return "\(months[p[1] - 1]) \(d)\(suf), \(p[0])"
    }
}
