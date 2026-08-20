import Foundation

/// A daily-notes day: the calendar day node plus its parsed date, for the Journal view.
public struct JournalDay: Identifiable, Sendable {
    /// The day node the rest of the app treats as *the* day: navigation target, backlink
    /// owner, history page id.
    public let id: String
    /// Every day node the doc holds for this date, `id` first. Normally just one — but two
    /// devices can each create today before either has seen the other's insert, and until the
    /// server merges them the doc really does carry two. Rendering the union keeps the
    /// duplicate off screen without hiding anything that was typed into it.
    public let ids: [String]
    public let title: String
    public let date: Date

    public init(id: String, ids: [String]? = nil, title: String, date: Date) {
        self.id = id; self.ids = ids ?? [id]; self.title = title; self.date = date
    }
}

public enum Journal {
    /// All calendar day nodes, most recent first (like the web app's daily notes). Identity + label
    /// come from the day's stable `cd` field (not its editable title), so renaming a day's text
    /// doesn't change where it sorts or how it's labelled — matching the web.
    ///
    /// **One row per date.** Every client checks "does today exist?" against its own copy of the
    /// doc, which cannot see a day another device created seconds ago; the server settles it
    /// (`mergeDuplicateCalNodes`), but until that round trip lands the doc holds two day nodes
    /// for the same date and the journal showed the date twice. Same-date nodes are folded into
    /// one `JournalDay` here, picking the survivor the server would pick — reachable from the
    /// root first, then oldest, then by id — so both ends converge on the same node.
    public static func days(_ doc: RDoc) -> [JournalDay] {
        var byDate: [Date: [(id: String, title: String)]] = [:]
        var order: [Date] = []
        for (id, node) in doc.nodes where node.cal == "day" {
            let date: Date, title: String
            if let cd = node.cd, let parsed = parseCd(cd) {
                date = parsed; title = label(for: parsed)
            } else {
                title = node.text ?? ""   // fallback for day nodes without a cd field
                date = parseDate(title) ?? .distantPast
            }
            if byDate[date] == nil { byDate[date] = []; order.append(date) }
            byDate[date]!.append((id, title))
        }
        var reachable: Set<String>?   // computed lazily: only a duplicate needs it
        return order.map { date -> JournalDay in
            let entries = byDate[date]!
            guard entries.count > 1 else {
                return JournalDay(id: entries[0].id, title: entries[0].title, date: date)
            }
            if reachable == nil { reachable = reachableIDs(doc) }
            let ids = entries.map(\.id).sorted { a, b in
                let ra = reachable!.contains(a), rb = reachable!.contains(b)
                if ra != rb { return ra }
                let ca = doc.nodes[a]?.c ?? doc.nodes[a]?.m ?? .greatestFiniteMagnitude
                let cb = doc.nodes[b]?.c ?? doc.nodes[b]?.m ?? .greatestFiniteMagnitude
                if ca != cb { return ca < cb }
                return a < b
            }
            let title = entries.first { $0.id == ids[0] }?.title ?? entries[0].title
            return JournalDay(id: ids[0], ids: ids, title: title, date: date)
        }
        .sorted { $0.date > $1.date }
    }

    /// Ids reachable from the document root — a day that hangs off nothing must never win a
    /// duplicate tie-break, or the visible one gets folded into an invisible one.
    private static func reachableIDs(_ doc: RDoc) -> Set<String> {
        var seen: Set<String> = [doc.root]
        var stack = [doc.root]
        while let id = stack.popLast() {
            for child in doc.nodes[id]?.children ?? [] where !seen.contains(child) {
                seen.insert(child); stack.append(child)
            }
        }
        return seen
    }

    /// A Gregorian calendar in the device's (live) time zone — the parsing/labelling calendar.
    /// Held as a `let` because `days` runs on every Journal re-render: building a `DateFormatter`
    /// per day node was the single most expensive thing in that path.
    private static let cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.locale = Locale(identifier: "en_US_POSIX")
        c.timeZone = .autoupdatingCurrent
        return c
    }()

    /// English month names — the canonical day title is `en_US_POSIX`, never localized.
    private static let months = ["January", "February", "March", "April", "May", "June",
                                 "July", "August", "September", "October", "November", "December"]

    /// "2026-07-16" → Date. Hand-parsed (no `DateFormatter`): strict about the three numeric
    /// components, so a malformed `cd` still returns nil rather than rolling over.
    static func parseCd(_ cd: String) -> Date? {
        let parts = cd.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              (1...12).contains(m), (1...31).contains(d) else { return nil }
        return cal.date(from: DateComponents(year: y, month: m, day: d))
    }

    /// Date → "July 16th, 2026" (the canonical journal-day title).
    public static func label(for date: Date) -> String {
        let c = cal.dateComponents([.day, .month, .year], from: date)
        guard let day = c.day, let month = c.month, let year = c.year, (1...12).contains(month) else { return "" }
        let suffix: String
        if (11...13).contains(day % 100) { suffix = "th" }
        else { switch day % 10 { case 1: suffix = "st"; case 2: suffix = "nd"; case 3: suffix = "rd"; default: suffix = "th" } }
        return "\(months[month - 1]) \(day)\(suffix), \(year)"
    }

    /// "July 14th, 2026" → a Date (strips the ordinal suffix).
    static func parseDate(_ text: String) -> Date? {
        let stripped: String
        if let re = try? NSRegularExpression(pattern: "(\\d+)(st|nd|rd|th)") {
            let ns = text as NSString
            stripped = re.stringByReplacingMatches(
                in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "$1"
            )
        } else {
            stripped = text
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMMM d, yyyy"
        return formatter.date(from: stripped)
    }
}
