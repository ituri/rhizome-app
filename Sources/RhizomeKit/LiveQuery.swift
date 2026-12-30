import Foundation

// Live `{{query:…}}` blocks — a port of the web client's engine (public/pages.js
// `parseLiveQuery` / `evalLiveQuery` / `buildQuery*`, public/app.js `nodeMatchesCond` and the
// search-field engine). Pure: it reads an `RDoc` and returns plain models, the SwiftUI view in
// the app only draws them. Keep it in step with the web — the two must return the same blocks.

/// Which result view a query asked for via `{view:…}` (`list` is the default, `kanban` = board).
public enum LiveQueryView: String, Sendable {
    case list, table, board, calendar
}

/// One search-DSL field condition, e.g. `{is:todo}` → kind "is", value "todo" (value lowercased,
/// `text:` becomes kind "textfmt" exactly as in the web).
public struct LiveQueryCondition: Sendable, Equatable {
    public var kind: String
    public var value: String
}

/// The parsed query: page refs, date leaves (for `{between}`), field filters and boolean groups.
public indirect enum LiveQueryClause: Sendable, Equatable {
    case ref(String)
    /// a `#tag` (or `#[[multi word]]`, `multi`) with no page of its own — matched on block text
    case tag(String, multi: Bool)
    case date(String)
    case filter(LiveQueryCondition)
    case group(String, [LiveQueryClause])   // "and" | "or" | "not" | "between"
}

/// A block's attribute (`Key:: value`): the key as written, its first value and all values.
public struct LiveQueryAttribute: Sendable {
    public var key: String
    public var value: String
    public var values: [String]
}

/// One row of the list view: a result block plus the trail from its page down to it.
public struct LiveQueryRow: Sendable, Identifiable {
    public var id: String
    public var crumbs: [String]
}

/// The list view's page groups (web `buildRefGroups`: by source page, at most 30 rows each).
public struct LiveQueryGroup: Sendable, Identifiable {
    public var id: String { pageID }
    public var pageID: String
    public var title: String
    public var rows: [LiveQueryRow]
}

/// The table view: fixed Text / Page / Date columns plus attribute columns.
public struct LiveQueryTable: Sendable {
    public struct Row: Sendable, Identifiable {
        public var id: String
        public var pageID: String
        public var pageTitle: String
        public var date: String
        public var cells: [String]   // one per attribute column, "" when the block lacks it
    }
    public var columns: [String]     // attribute headers, as written
    public var rows: [Row]
}

/// One board column: a source page, or one value of the `{group:Key}` attribute.
public struct LiveQueryColumn: Sendable, Identifiable {
    public var id: String
    public var title: String
    public var pageID: String?       // set when the column is a page (its header links there)
    public var ids: [String]
}

/// The calendar view: one month grid (the earliest result's month, else the current month).
public struct LiveQueryCalendar: Sendable {
    public var year: Int
    public var month: Int            // 1-based
    public var lead: Int             // empty cells before day 1
    public var days: Int             // days in the month
    public var weekStart: Int        // 0 = Sunday, 1 = Monday
    public var byDay: [Int: [String]]  // day of month → result ids
    public var labels: [String: String]  // result id → chip text (first 40 characters)
    public var undated: Int
}

/// Everything the view needs for one query block.
public struct LiveQueryResult: Sendable {
    public enum Status: Sendable, Equatable {
        case ok
        case invalid                 // no parseable clause ("Invalid query.")
        case unsupported([String])   // filters the app cannot evaluate faithfully
    }
    public var status: Status = .ok
    public var view: LiveQueryView = .list
    public var ids: [String] = []
    public var groups: [LiveQueryGroup] = []
    public var table: LiveQueryTable?
    public var columns: [LiveQueryColumn] = []
    public var calendar: LiveQueryCalendar?

    public init() {}

    /// The header line under the block: "N results", plus the view when it isn't the list.
    public var summary: String {
        "\(ids.count) result\(ids.count == 1 ? "" : "s")" + (view == .list ? "" : " · \(view.rawValue)")
    }
}

public final class LiveQueryEngine {
    public let doc: RDoc
    private let parent: [String: String]
    private let cal: Calendar
    private let now: Date
    /// 0 = Sunday, 1 = Monday — the web's `settings.weekStart` (default Monday).
    public let weekStart: Int

    private var plainCache: [String: String] = [:]
    private var attrCache: [String: [String: LiveQueryAttribute]] = [:]

    public init(doc: RDoc, parentMap: [String: String]? = nil, now: Date = Date(),
                calendar: Calendar? = nil, weekStart: Int = 1) {
        self.doc = doc
        if let parentMap {
            parent = parentMap
        } else {
            var map: [String: String] = [:]
            for (id, node) in doc.nodes { for c in node.children ?? [] { map[c] = id } }
            parent = map
        }
        var c = calendar ?? Calendar(identifier: .gregorian)
        if calendar == nil { c.timeZone = .autoupdatingCurrent }
        cal = c
        self.now = now
        self.weekStart = weekStart
    }

    // MARK: - Run

    /// Parse + evaluate + lay out the query in block `selfID` whose raw text is `text`.
    public func run(text: String, selfID: String) -> LiveQueryResult {
        var out = LiveQueryResult()
        out.view = Self.view(of: text)
        guard let ast = parse(text) else { out.status = .invalid; return out }
        let missing = Self.unsupportedFilters(in: ast)
        if !missing.isEmpty { out.status = .unsupported(missing); return out }
        let ids = evaluate(ast, selfID: selfID).filter { doc.nodes[$0] != nil }
        out.ids = ids
        guard !ids.isEmpty else { return out }
        switch out.view {
        case .list: out.groups = listGroups(ids)
        case .table: out.table = table(ids, columns: Self.columnsHint(of: text))
        case .board: out.columns = board(ids, groupBy: Self.groupHint(of: text))
        case .calendar: out.calendar = calendarMonth(ids)
        }
        return out
    }

    // MARK: - Hints

    /// `{view:…}` → the result view (web `queryView`).
    public static func view(of text: String) -> LiveQueryView {
        guard let m = firstMatch(viewRE, text), let v = m[1]?.lowercased() else { return .list }
        if v == "kanban" { return .board }
        return LiveQueryView(rawValue: v) ?? .list
    }

    /// `{group:Key}` → the attribute key to group the board by, as written.
    public static func groupHint(of text: String) -> String? {
        guard let m = firstMatch(groupRE, plainOf(text)), let v = m[1] else { return nil }
        let key = v.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    /// `{cols:A, B}` → the table's attribute columns, in that order, as written.
    public static func columnsHint(of text: String) -> [String]? {
        guard let m = firstMatch(colsRE, plainOf(text)), let v = m[1] else { return nil }
        let cols = v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return cols.isEmpty ? nil : cols
    }

    // MARK: - Doc helpers (web pages.js / app.js)

    /// Web `plainOf`: the text content of an HTML fragment, `&nbsp;` as a plain space.
    public static func plainOf(_ html: String?) -> String {
        guard let html, !html.isEmpty else { return "" }
        var out = ""
        out.reserveCapacity(html.count)
        var inTag = false
        for ch in html {
            if inTag { if ch == ">" { inTag = false }; continue }
            if ch == "<" { inTag = true; continue }
            out.append(ch)
        }
        if out.contains("&") { out = decodeEntities(out) }
        return out.replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    private static func decodeEntities(_ s: String) -> String {
        let named: [String: String] = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}"]
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            let ch = s[i]
            if ch == "&", let semi = s[i...].prefix(12).firstIndex(of: ";") {
                let name = String(s[s.index(after: i)..<semi])
                var rep: String?
                if name.hasPrefix("#x") || name.hasPrefix("#X") {
                    if let v = UInt32(name.dropFirst(2), radix: 16), let u = Unicode.Scalar(v) { rep = String(Character(u)) }
                } else if name.hasPrefix("#") {
                    if let v = UInt32(name.dropFirst()), let u = Unicode.Scalar(v) { rep = String(Character(u)) }
                } else {
                    rep = named[name]
                }
                if let rep { out += rep; i = s.index(after: semi); continue }
            }
            out.append(ch)
            i = s.index(after: i)
        }
        return out
    }

    private static func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The plain text of a node (cached).
    public func plain(_ id: String) -> String {
        if let p = plainCache[id] { return p }
        let p = Self.plainOf(doc.nodes[id]?.text)
        plainCache[id] = p
        return p
    }

    /// A mirror shows its target's content (web `contentIdOf`).
    public func contentID(_ id: String) -> String {
        if let t = doc.nodes[id]?.mirror, doc.nodes[t] != nil { return t }
        return id
    }

    private func isCalRoot(_ id: String) -> Bool { doc.nodes[id]?.cal == "root" }

    /// Top-down ancestors (web `ancestorsOf`).
    private func ancestors(_ id: String) -> [String] {
        var out: [String] = []
        var p = parent[id]
        var guardN = 0
        while let cur = p, guardN < 10_000 { out.append(cur); p = parent[cur]; guardN += 1 }
        return out.reversed()
    }

    /// The page containing a node: the node itself when top-level (web `pageOf`).
    private func pageOf(_ id: String) -> String {
        let chain = ancestors(id)
        if chain.isEmpty { return id }
        return chain.count > 1 ? chain[1] : id
    }

    /// Results from daily notes group under their day page (web `refGroupOf`).
    public func refGroupOf(_ id: String) -> String {
        var p: String? = id
        var guardN = 0
        while let cur = p, guardN < 10_000 {
            if doc.nodes[cur]?.cal == "day" { return cur }
            p = parent[cur]; guardN += 1
        }
        return pageOf(id)
    }

    /// Every direct child of the root except the calendar container (web `pagesOf`).
    private lazy var pages: [String] = {
        guard doc.nodes[doc.root] != nil else { return [] }
        return (doc.nodes[doc.root]?.children ?? []).filter { !isCalRoot($0) }
    }()

    /// Web `parseAttribute`: "Key:: value" at a block's start.
    public func parseAttribute(_ id: String) -> (key: String, value: String)? {
        guard doc.nodes[id] != nil else { return nil }
        let text = plain(id)
        guard text.contains("::"), let m = Self.firstMatch(Self.attrRE, text),
              let k = m[1], let v = m[2] else { return nil }
        return (Self.trim(k), Self.trim(v))
    }

    /// Web `attrsOf`: the node's own attribute plus its direct children's, by lowercased key.
    public func attrs(of id: String) -> [String: LiveQueryAttribute] {
        if let c = attrCache[id] { return c }
        var out: [String: LiveQueryAttribute] = [:]
        func take(_ nid: String) {
            guard let a = parseAttribute(nid), !a.value.isEmpty else { return }
            let k = a.key.lowercased()
            if out[k] != nil { out[k]!.values.append(a.value) }
            else { out[k] = LiveQueryAttribute(key: a.key, value: a.value, values: [a.value]) }
        }
        take(id)
        for c in doc.nodes[id]?.children ?? [] { take(c) }
        attrCache[id] = out
        return out
    }

    /// lowercased alias → page id, from each page's `Aliases:: a, b` child (web `pageAliasMap`).
    private lazy var aliases: [String: String] = {
        var map: [String: String] = [:]
        for pid in pages {
            for cid in doc.nodes[contentID(pid)]?.children ?? [] {
                guard let a = parseAttribute(cid), a.key.lowercased() == "aliases" else { continue }
                for raw in a.value.split(separator: ",", omittingEmptySubsequences: false) {
                    var s = String(raw)
                    if s.hasPrefix("[[") { s.removeFirst(2) }
                    if s.hasSuffix("]]") { s.removeLast(2) }
                    let alias = Self.trim(s).lowercased()
                    if !alias.isEmpty, map[alias] == nil { map[alias] = pid }
                }
                break   // one Aliases block per page
            }
        }
        return map
    }()

    /// Web `findPageByTitle`: a top-level page by title (case-insensitive), else by alias.
    public func findPageByTitle(_ title: String) -> String? {
        let want = Self.trim(title).lowercased()
        guard !want.isEmpty else { return nil }
        if let id = pages.first(where: { Self.trim(plain($0)).lowercased() == want }) { return id }
        return aliases[want]
    }

    /// Web `parseRoamDate`: "July 14th, 2026" → "2026-07-14".
    public static func parseRoamDate(_ title: String) -> String? {
        guard let m = firstMatch(roamDateRE, trim(title)), let mon = m[1], let d = m[2].flatMap({ Int($0) }),
              let y = m[3], let mi = monthsLong.firstIndex(of: mon) else { return nil }
        return "\(y)-\(pad2(mi + 1))-\(pad2(d))"
    }

    // MARK: - Parse (web parseLiveQuery)

    private enum Token { case open(String), filter(LiveQueryCondition), close, page(String), tag(String, Bool), date(String) }

    public func parse(_ raw: String) -> LiveQueryClause? {
        guard let qm = Self.firstMatch(Self.queryRE, raw), let inner = qm[1] else { return nil }
        // {view:…}{group:…}{sort:…}{cols:…} are rendering hints, not match clauses
        let body = Self.hintRE.stringByReplacingMatches(
            in: inner, range: NSRange(location: 0, length: (inner as NSString).length), withTemplate: " ")
        var tokens: [Token] = []
        for m in Self.allMatches(Self.tokenRE, body) {
            if let op = m[1] { tokens.append(.open(op)); continue }
            if let field = m[2] {
                let f = field.lowercased()
                tokens.append(.filter(LiveQueryCondition(kind: f == "text" ? "textfmt" : f,
                                                         value: Self.trim(m[3] ?? "").lowercased())))
                continue
            }
            if m[4] != nil { tokens.append(.close); continue }
            if let id = m[5] {   // an existing anchor: a day node is a date, anything else a page
                if let cd = doc.nodes[id]?.cd, !cd.isEmpty { tokens.append(.date(cd)) } else { tokens.append(.page(id)) }
                continue
            }
            let name = Self.trim(m[6] ?? m[7] ?? m[8] ?? "")
            if name.isEmpty { continue }
            if let iso = Self.parseRoamDate(name) { tokens.append(.date(iso)); continue }
            if let id = findPageByTitle(name) { tokens.append(.page(id)) }
            // a #tag with no page of its own (MCP, capture, Obsidian sync): match its text (web parity)
            else if m[7] != nil || m[8] != nil { tokens.append(.tag(name, m[7] != nil)) }
        }
        var i = 0
        func parseOne() -> LiveQueryClause? {
            guard i < tokens.count else { return nil }
            switch tokens[i] {
            case .page(let id): i += 1; return .ref(id)
            case .tag(let name, let multi): i += 1; return .tag(name, multi: multi)
            case .date(let iso): i += 1; return .date(iso)
            case .filter(let c): i += 1; return .filter(c)
            case .open(let op):
                i += 1
                var children: [LiveQueryClause] = []
                while i < tokens.count {
                    if case .close = tokens[i] { break }
                    if let c = parseOne() { children.append(c) } else { i += 1 }
                }
                i += 1   // consume the matching }
                return .group(op, children)
            case .close:
                i += 1
                return nil
            }
        }
        return parseOne()
    }

    // MARK: - Evaluate (web evalLiveQuery)

    /// An insertion-ordered id set (the web's `Set` keeps insertion order, and result order
    /// follows from it).
    private struct OSet {
        var list: [String] = []
        var set: Set<String> = []
        init() {}
        init(_ ids: [String]) { for id in ids { insert(id) } }
        mutating func insert(_ id: String) { if set.insert(id).inserted { list.append(id) } }
        mutating func remove(_ id: String) { if set.remove(id) != nil { list.removeAll { $0 == id } } }
        func contains(_ id: String) -> Bool { set.contains(id) }
        func subtracting(_ other: OSet) -> OSet {
            var o = OSet(); o.list = list.filter { !other.set.contains($0) }; o.set = Set(o.list); return o
        }
        func intersecting(_ other: OSet) -> OSet {
            var o = OSet(); o.list = list.filter { other.set.contains($0) }; o.set = Set(o.list); return o
        }
    }

    /// All node ids in the order the web iterates `doc.nodes`: its keys keep insertion
    /// (= creation) order, which the app's dictionary lost. Creation time (`c`, else `m`)
    /// restores it; ties fall back to outline order.
    private lazy var nodeOrder: [String] = {
        var dfs: [String: Int] = [:]
        var stack = [doc.root]
        var n = 0
        while let id = stack.popLast() {
            guard dfs[id] == nil else { continue }
            dfs[id] = n; n += 1
            for c in (doc.nodes[id]?.children ?? []).reversed() { stack.append(c) }
        }
        return doc.nodes.keys.sorted { a, b in
            let ta = doc.nodes[a]?.c ?? doc.nodes[a]?.m ?? 0
            let tb = doc.nodes[b]?.c ?? doc.nodes[b]?.m ?? 0
            if ta != tb { return ta < tb }
            let da = dfs[a] ?? Int.max, db = dfs[b] ?? Int.max
            if da != db { return da < db }
            return a < b
        }
    }()

    private var selfID = ""

    private func isResult(_ id: String) -> Bool {
        guard id != selfID, let n = doc.nodes[id], let text = n.text, !text.isEmpty, !isCalRoot(id) else { return false }
        return !Self.trim(plain(id)).isEmpty && !text.contains("{{query:")   // query blocks aren't results
    }

    private lazy var universeIDs: [String] = nodeOrder.filter(isResult)

    public func evaluate(_ ast: LiveQueryClause, selfID: String) -> [String] {
        if self.selfID != selfID {   // isResult depends on selfID → rebuild the universe
            self.selfID = selfID
            universeIDs = nodeOrder.filter(isResult)
        }
        var res = ev(ast)
        res.remove(selfID)
        return res.list
    }

    private func refMatches(_ pageID: String) -> OSet {
        var out = OSet()
        let title = Self.trim(plain(pageID))
        let tagRe = Self.tagRegex(for: title)
        let needle = "#/n/" + pageID
        for id in universeIDs {
            let text = doc.nodes[id]?.text ?? ""
            // a block matches a page ref if it links/tags the page, or lives on it (not the title)
            if text.contains(needle) || (tagRe.map { Self.test($0, text) } ?? false)
                || (id != pageID && refGroupOf(id) == pageID) {
                out.insert(id)
            }
        }
        return out
    }

    private func ev(_ node: LiveQueryClause?) -> OSet {
        guard let node else { return OSet(universeIDs) }   // web ev({}) → an empty `and` → everything
        switch node {
        case .ref(let id): return refMatches(id)
        case .tag(let name, let multi):
            let esc = NSRegularExpression.escapedPattern(for: name)
            guard let re = try? NSRegularExpression(pattern: multi
                ? #"[#@]\[\["# + esc + #"\]\]"#
                : "[#@]" + esc + #"(?![\p{L}\p{N}_\-/])"#) else { return OSet() }
            var out = OSet()
            for id in universeIDs where Self.test(re, doc.nodes[id]?.text ?? "") { out.insert(id) }
            return out
        case .date: return OSet()   // only meaningful inside {between}
        case .filter(let cond):
            var out = OSet()
            for id in universeIDs where matches(id, cond) { out.insert(id) }
            return out
        case .group(let op, let children):
            if op == "between" {
                var isos: [String] = []
                for c in children { if case .date(let iso) = c, !iso.isEmpty { isos.append(iso) } }
                isos.sort()
                var out = OSet()
                guard isos.count >= 2 else { return out }
                let a = isos[0], b = isos[1]
                for id in universeIDs {
                    if let cd = doc.nodes[refGroupOf(id)]?.cd, !cd.isEmpty, cd >= a, cd <= b { out.insert(id) }
                }
                return out
            }
            if op == "not" {
                return OSet(universeIDs).subtracting(ev(children.first))
            }
            let pos = children.filter { if case .group("not", _) = $0 { return false }; return true }
            let negs = children.compactMap { c -> [LiveQueryClause]? in
                if case .group("not", let k) = c { return k }; return nil
            }
            var acc: OSet
            if op == "or" {
                acc = OSet()
                for c in pos { for x in ev(c).list { acc.insert(x) } }
                if pos.isEmpty { acc = OSet(universeIDs) }
            } else if pos.isEmpty {
                acc = OSet(universeIDs)
            } else {   // and (default)
                acc = ev(pos[0])
                for c in pos.dropFirst() { acc = acc.intersecting(ev(c)) }
            }
            for k in negs { acc = acc.subtracting(ev(k.first)) }
            return acc
        }
    }

    // MARK: - Field filters (web nodeMatchesCond / nodeMeetsCond / nodeMeetsTextFormat)

    /// Conditions the app cannot evaluate: `is:shared` needs the share list, which only the
    /// web client loads.
    public static func isUnsupported(_ cond: LiveQueryCondition) -> Bool {
        cond.kind == "is" && cond.value == "shared"
    }

    /// The unsupported filters a query uses ("is:shared"), each once, in query order.
    public static func unsupportedFilters(in ast: LiveQueryClause) -> [String] {
        var out: [String] = []
        func walk(_ c: LiveQueryClause) {
            switch c {
            case .filter(let f) where isUnsupported(f):
                let label = "\(f.kind):\(f.value)"
                if !out.contains(label) { out.append(label) }
            case .group(_, let kids): kids.forEach(walk)
            default: break
            }
        }
        walk(ast)
        return out
    }

    public func matches(_ id: String, _ cond: LiveQueryCondition) -> Bool {
        let cid = contentID(id)
        guard let n = doc.nodes[cid] else { return false }
        let text = n.text ?? ""
        let note = n.note ?? ""
        let html = text + " " + note
        if cond.kind == "textfmt" {
            let map = ["bold": "<b>", "italic": "<i>", "underline": "<u>", "strike": "<s>", "code": "<code>", "color": "tc-"]
            guard let needle = map[cond.value] else { return false }
            return html.contains(needle)
        }
        let v = cond.value
        switch cond.kind {
        case "text":
            return (plain(cid) + " " + note).lowercased().contains(v)
        case "is":
            switch v {
            case "complete", "completed", "done": return n.done ?? false
            case "incomplete": return !(n.done ?? false)
            case "todo": return n.format == "todo"
            case "mirror": return n.mirror != nil && !(n.mirror ?? "").isEmpty
            case "heading": return ["h1", "h2", "h3"].contains(n.format ?? "")
            case "shared": return false   // reported up front by unsupportedFilters
            default: return false
            }
        case "has":
            switch v {
            case "note": return !Self.trim(note).isEmpty
            case "date": return !pillDates(html).isEmpty
            case "file", "image": return !(n.files ?? []).isEmpty
            case "comment": return !(n.comments ?? []).isEmpty
            case "link": return html.contains("<a ")
            case "tag": return Self.test(Self.hasTagRE, plain(cid))
            default: return false
            }
        case "highlight":
            return v == "any" || v.isEmpty ? Self.test(Self.highlightRE, html) : html.contains("hl-" + v)
        case "attr":
            // {attr:Key} → the block (or a direct child) carries "Key:: …";
            // {attr:Key=needle} also requires a value containing the needle
            let key: String, needle: String
            if let eq = v.firstIndex(of: "=") {
                key = Self.trim(String(v[..<eq])).lowercased()
                needle = Self.trim(String(v[v.index(after: eq)...])).lowercased()
            } else {
                key = Self.trim(v).lowercased(); needle = ""
            }
            guard !key.isEmpty, let a = attrs(of: cid)[key] else { return false }
            return needle.isEmpty || a.values.contains { $0.lowercased().contains(needle) }
        case "changed", "created":
            let ts = cond.kind == "created" ? (n.c ?? n.m ?? 0) : (n.m ?? 0)
            let nowMs = now.timeIntervalSince1970 * 1000
            var ms: Double?
            if v == "today" {
                ms = nowMs - cal.startOfDay(for: now).timeIntervalSince1970 * 1000
            } else if let m = Self.firstMatch(Self.durationRE, v), let num = m[1].flatMap({ Double($0) }), let u = m[2] {
                let unit: Double = u == "h" ? 3600e3 : u == "w" ? 604800e3 : u == "m" ? 2592000e3 : 86400e3
                ms = num * unit
            }
            guard let ms else { return false }
            return nowMs - ts <= ms
        case "date":
            guard let r = resolveDateRange(v) else { return false }
            return pillDates(html).contains { $0 >= r.from && $0 <= r.to }
        case "date-before":
            guard let r = resolveDateRange(v) else { return false }
            return pillDates(html).contains { $0 < r.from }
        case "date-after":
            guard let r = resolveDateRange(v) else { return false }
            return pillDates(html).contains { $0 > r.to }
        case "day-of-week":
            let days = ["sunday": 0, "monday": 1, "tuesday": 2, "wednesday": 3, "thursday": 4, "friday": 5, "saturday": 6]
            guard let wd = days[v] else { return false }
            return pillDates(html).contains { iso in
                guard let d = dateOf(iso) else { return false }
                return cal.component(.weekday, from: d) - 1 == wd
            }
        case "in":
            var q = v
            if q.hasPrefix("note:") { q.removeFirst(5) }
            return note.lowercased().contains(q)
        case "on":
            return pillDates(html).contains(v)
        case "link":
            let hrefs = Self.allMatches(Self.hrefRE, html).compactMap { $0[1]?.lowercased() }
            return v.isEmpty ? !hrefs.isEmpty : hrefs.contains { $0.contains(v) }
        case "namespace":
            let title = Self.trim(plain(cid)).lowercased()
            var ns = v
            while ns.hasSuffix("/") { ns.removeLast() }
            return ns.isEmpty ? title.dropFirst().contains("/") : title.hasPrefix(ns + "/")
        default:
            return false
        }
    }

    /// Web `pillDates`: every ISO date an item references — `<time datetime>` pills (both ends
    /// of a range) plus links to journal days.
    public func pillDates(_ html: String) -> [String] {
        var out: [String] = []
        if html.contains("datetime=") {
            for m in Self.allMatches(Self.datetimeRE, html) {
                if let a = m[1] { out.append(a) }
                if let b = m[2] { out.append(b) }
            }
        }
        if html.contains("#/n/") {
            for m in Self.allMatches(Self.nodeLinkRE, html) {
                if let id = m[1], let t = doc.nodes[id], t.cal == "day", let cd = t.cd, !cd.isEmpty { out.append(cd) }
            }
        }
        return out
    }

    // MARK: - Dates (web resolveDateRange / nlDate)

    private func dateOf(_ iso: String) -> Date? {
        let p = iso.split(separator: "-")
        guard p.count == 3, let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]) else { return nil }
        return mk(y, m - 1, d)
    }

    /// JS `new Date(y, m0, d)`: out-of-range months and days roll over instead of clamping.
    private func mk(_ y: Int, _ m0: Int, _ d: Int) -> Date {
        let yy = y + Int((Double(m0) / 12).rounded(.down))
        let mm = ((m0 % 12) + 12) % 12
        let first = cal.date(from: DateComponents(year: yy, month: mm + 1, day: 1)) ?? now
        return cal.date(byAdding: .day, value: d - 1, to: first) ?? first
    }

    private func ymd(_ d: Date) -> (y: Int, m0: Int, d: Int) {
        let c = cal.dateComponents([.year, .month, .day], from: d)
        return (c.year ?? 1970, (c.month ?? 1) - 1, c.day ?? 1)
    }

    public func isoOf(_ d: Date) -> String {
        let c = ymd(d)
        return "\(Self.pad4(c.y))-\(Self.pad2(c.m0 + 1))-\(Self.pad2(c.d))"
    }

    private var today: Date { cal.startOfDay(for: now) }
    private func addDays(_ base: Date, _ n: Int) -> Date { cal.date(byAdding: .day, value: n, to: base) ?? base }
    private func dow(_ d: Date) -> Int { cal.component(.weekday, from: d) - 1 }

    /// A date-filter value (ISO, natural language, or a named span) → an inclusive ISO range.
    public func resolveDateRange(_ value: String) -> (from: String, to: String)? {
        let raw = Self.trim(value).lowercased()
        if raw.isEmpty { return nil }
        if Self.test(Self.isoRE, raw) { return (raw, raw) }
        let t = today
        func span(_ a: Date, _ b: Date) -> (from: String, to: String) { (isoOf(a), isoOf(b)) }
        func weekOf(_ base: Date) -> (from: String, to: String) {
            let s = addDays(base, -((dow(base) - weekStart + 7) % 7))
            return span(s, addDays(s, 6))
        }
        func monthOf(_ y: Int, _ m0: Int) -> (from: String, to: String) { span(mk(y, m0, 1), mk(y, m0 + 1, 0)) }
        let c = ymd(t)
        switch raw.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ") {
        case "today": return span(t, t)
        case "tomorrow": return span(addDays(t, 1), addDays(t, 1))
        case "yesterday": return span(addDays(t, -1), addDays(t, -1))
        case "this week": return weekOf(t)
        case "next week": return weekOf(addDays(t, 7))
        case "last week": return weekOf(addDays(t, -7))
        case "this month": return monthOf(c.y, c.m0)
        case "next month": return monthOf(c.y, c.m0 + 1)
        case "last month": return monthOf(c.y, c.m0 - 1)
        default: break
        }
        guard let hit = nlDate(raw) else { return nil }
        return (hit.iso, hit.iso2 ?? hit.iso)
    }

    private struct NLHit { var iso: String; var iso2: String?; var start: Int; var phrase: String }

    /// Web `nlDate`: a date phrase (or "<a> - <b>" range) at the end of `before`.
    private func nlDate(_ before: String) -> NLHit? {
        if let sep = Self.firstMatch(Self.rangeSepRE, before), let l = sep[1], let r = sep[2],
           let right = nlDateSingle(r), let left = nlDateSingle(l),
           right.start == 0, left.start + left.phrase.utf16.count == l.utf16.count {
            let ns = before as NSString
            return NLHit(iso: left.iso, iso2: right.iso, start: left.start,
                         phrase: ns.substring(from: left.start))
        }
        return nlDateSingle(before)
    }

    private static let numWords = ["one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
                                   "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12]
    private static let weekdays = ["sun": 0, "mon": 1, "tue": 2, "wed": 3, "thu": 4, "fri": 5, "sat": 6]
    private static let monthIdx = ["jan": 0, "feb": 1, "mar": 2, "apr": 3, "may": 4, "jun": 5,
                                   "jul": 6, "aug": 7, "sep": 8, "oct": 9, "nov": 10, "dec": 11]

    private func nlDateSingle(_ before: String) -> NLHit? {
        let lower = before.lowercased()
        let t = today
        let tc = ymd(t)
        let matchers: [(NSRegularExpression, ([String?]) -> Date?)] = [
            (Self.nlIn, { m in
                guard let w = m[1], let u = m[2], let n = Self.numWords[w] ?? Int(w) else { return nil }
                if u.hasPrefix("day") { return self.addDays(t, n) }
                if u.hasPrefix("week") { return self.addDays(t, n * 7) }
                if u.hasPrefix("month") { return self.mk(tc.y, tc.m0 + n, tc.d) }
                return self.mk(tc.y + n, tc.m0, tc.d)
            }),
            (Self.nlRel, { m in
                let dir = m[1] == "next" ? 1 : m[1] == "last" ? -1 : 0
                if m[2] == "week" { return self.addDays(t, dir * 7) }
                if m[2] == "month" { return self.mk(tc.y, tc.m0 + dir, tc.d) }
                return self.mk(tc.y + dir, tc.m0, tc.d)
            }),
            (Self.nlNextWd, { m in
                guard let w = m[1].flatMap({ Self.weekdays[$0] }) else { return nil }
                let delta = (w - self.dow(t) + 7) % 7
                return self.addDays(t, (delta == 0 ? 7 : delta) + 7)
            }),
            (Self.nlWd, { m in
                guard let w = m[1].flatMap({ Self.weekdays[$0] }) else { return nil }
                return self.addDays(t, (w - self.dow(t) + 7) % 7)
            }),
            (Self.nlMonDay, { m in
                guard let mo = m[1].flatMap({ Self.monthIdx[String($0.prefix(3))] }), let day = m[2].flatMap({ Int($0) }),
                      (1...31).contains(day) else { return nil }
                var d = self.mk(m[3].flatMap { Int($0) } ?? tc.y, mo, day)
                if m[3] == nil, d < t { d = self.mk(tc.y + 1, mo, day) }
                return d
            }),
            (Self.nlDayMon, { m in
                guard let day = m[1].flatMap({ Int($0) }), let mo = m[2].flatMap({ Self.monthIdx[String($0.prefix(3))] }),
                      (1...31).contains(day) else { return nil }
                var d = self.mk(m[3].flatMap { Int($0) } ?? tc.y, mo, day)
                if m[3] == nil, d < t { d = self.mk(tc.y + 1, mo, day) }
                return d
            }),
            (Self.nlISO, { m in
                guard let y = m[1].flatMap({ Int($0) }), let mo = m[2].flatMap({ Int($0) }), let d = m[3].flatMap({ Int($0) }) else { return nil }
                return self.mk(y, mo - 1, d)
            }),
            (Self.nlSlash, { m in
                guard let a = m[1].flatMap({ Int($0) }), let b = m[2].flatMap({ Int($0) }) else { return nil }
                var yr = tc.y
                if let y = m[3], let yi = Int(y) { yr = y.count == 2 ? 2000 + yi : yi }
                var d = self.mk(yr, a - 1, b)
                if m[3] == nil, d < t { let c = self.ymd(d); d = self.mk(yr + 1, c.m0, c.d) }
                return d
            }),
            (Self.nlToday, { _ in t }),
            (Self.nlTomorrow, { _ in self.addDays(t, 1) }),
            (Self.nlYesterday, { _ in self.addDays(t, -1) }),
        ]
        let len = (before as NSString).length
        for (re, fn) in matchers {
            guard let m = Self.firstMatch(re, lower), var phrase = m[0] else { continue }
            var start = len - phrase.utf16.count
            if let f = phrase.first, f.isWhitespace { start += 1; phrase.removeFirst() }
            if let d = fn(m) { return NLHit(iso: isoOf(d), iso2: nil, start: start, phrase: phrase) }
        }
        return nil
    }

    // MARK: - Layout (web buildQuery*)

    /// A representative ISO date: the day page the block lives under, else its first date pill.
    public func blockDate(_ id: String) -> String? {
        if let g = doc.nodes[refGroupOf(id)], g.cal == "day", let cd = g.cd, !cd.isEmpty { return cd }
        return pillDates(doc.nodes[contentID(id)]?.text ?? "").sorted().first
    }

    /// The source page (id + title) a result belongs to.
    public func resultPage(_ id: String) -> (id: String, title: String) {
        let gid = refGroupOf(id)
        let t = Self.trim(plain(gid))
        return (gid, t.isEmpty ? "Untitled" : t)
    }

    /// The trail from the group's page down to the block, exclusive at both ends (web refCrumbsEl).
    private func crumbs(_ id: String, under gid: String) -> [String] {
        let chain = ancestors(id)
        guard let at = chain.firstIndex(of: gid) else { return [] }
        return chain[(at + 1)...].map { pid in
            let t = Self.trim(plain(pid))
            let label = t.isEmpty ? "Untitled" : t
            return label.count > 48 ? String(label.prefix(47)) + "…" : label
        }
    }

    private func listGroups(_ ids: [String]) -> [LiveQueryGroup] {
        var order: [String] = []
        var rows: [String: [LiveQueryRow]] = [:]
        for id in ids {
            let gid = refGroupOf(id)
            if rows[gid] == nil { order.append(gid); rows[gid] = [] }
            if rows[gid]!.count >= 30 { continue }
            rows[gid]!.append(LiveQueryRow(id: id, crumbs: crumbs(id, under: gid)))
        }
        return order.map { gid in
            let t = Self.trim(plain(gid))
            return LiveQueryGroup(pageID: gid, title: t.isEmpty ? "Untitled" : t, rows: rows[gid] ?? [])
        }
    }

    private func table(_ ids: [String], columns hint: [String]?) -> LiveQueryTable {
        let attrsByID = Dictionary(uniqueKeysWithValues: ids.map { ($0, attrs(of: contentID($0))) })
        var headers: [String] = []
        var keys: [String] = []
        if let hint {
            headers = hint
            keys = hint.map { $0.lowercased() }
        } else {
            // the attribute keys present in at least one result, most common first, then A–Z
            var count: [String: Int] = [:]
            var written: [String: String] = [:]
            for id in ids {
                for (k, a) in attrsByID[id] ?? [:] {
                    count[k, default: 0] += 1
                    if written[k] == nil { written[k] = a.key }
                }
            }
            keys = count.keys.sorted { a, b in
                let ca = count[a] ?? 0, cb = count[b] ?? 0
                if ca != cb { return ca > cb }
                return (written[a] ?? a).localizedCompare(written[b] ?? b) == .orderedAscending
            }
            keys = Array(keys.prefix(5))
            headers = keys.map { written[$0] ?? $0 }
        }
        let rows = ids.map { id -> LiveQueryTable.Row in
            let pg = resultPage(id)
            let a = attrsByID[id] ?? [:]
            return LiveQueryTable.Row(id: id, pageID: pg.id, pageTitle: pg.title, date: blockDate(id) ?? "",
                                      cells: keys.map { a[$0]?.value ?? "" })
        }
        return LiveQueryTable(columns: headers, rows: rows)
    }

    private func board(_ ids: [String], groupBy key: String?) -> [LiveQueryColumn] {
        var cols: [LiveQueryColumn] = []
        var index: [String: Int] = [:]
        if let key {
            let k = key.lowercased()
            var missing: [String] = []
            for id in ids {
                let v = Self.trim(attrs(of: contentID(id))[k]?.value ?? "")
                if v.isEmpty { missing.append(id); continue }
                // values group case-insensitively, titled as first seen; a value naming a page links it
                let ck = "v:" + v.lowercased()
                if let i = index[ck] { cols[i].ids.append(id) }
                else {
                    index[ck] = cols.count
                    cols.append(LiveQueryColumn(id: ck, title: v, pageID: findPageByTitle(v), ids: [id]))
                }
            }
            if !missing.isEmpty { cols.append(LiveQueryColumn(id: "none", title: "No \(key)", pageID: nil, ids: missing)) }
        } else {
            for id in ids {
                let pg = resultPage(id)
                if let i = index[pg.id] { cols[i].ids.append(id) }
                else { index[pg.id] = cols.count; cols.append(LiveQueryColumn(id: "p:" + pg.id, title: pg.title, pageID: pg.id, ids: [id])) }
            }
        }
        return cols
    }

    private func calendarMonth(_ ids: [String]) -> LiveQueryCalendar {
        var byISO: [String: [String]] = [:]
        var undated = 0
        var labels: [String: String] = [:]
        for id in ids {
            if let d = blockDate(id) { byISO[d, default: []].append(id) } else { undated += 1 }
        }
        let anchor = byISO.keys.sorted().first ?? isoOf(now)
        let p = anchor.split(separator: "-")
        let ay = p.count > 0 ? Int(p[0]) ?? ymd(now).y : ymd(now).y
        let am = p.count > 1 ? Int(p[1]) ?? 1 : 1
        let first = mk(ay, am - 1, 1)
        let lead = (dow(first) - weekStart + 7) % 7
        let days = ymd(mk(ay, am, 0)).d
        var byDay: [Int: [String]] = [:]
        for day in 1...max(days, 1) {
            let iso = "\(Self.pad4(ay))-\(Self.pad2(am))-\(Self.pad2(day))"
            if let list = byISO[iso] {
                byDay[day] = list
                for id in list { labels[id] = String(plain(contentID(id)).prefix(40)) }
            }
        }
        return LiveQueryCalendar(year: ay, month: am, lead: lead, days: days, weekStart: weekStart,
                                 byDay: byDay, labels: labels, undated: undated)
    }

    // MARK: - Regex plumbing

    private static func pad2(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
    private static func pad4(_ n: Int) -> String {
        let s = String(n); return s.count >= 4 ? s : String(repeating: "0", count: 4 - s.count) + s
    }

    private static func re(_ p: String, _ opts: NSRegularExpression.Options = []) -> NSRegularExpression {
        // patterns are literals: a failure is a programming error caught by the tests
        try! NSRegularExpression(pattern: p, options: opts)
    }

    /// Capture groups of the first match (index 0 = whole match; nil = group didn't take part).
    static func firstMatch(_ re: NSRegularExpression, _ s: String) -> [String?]? {
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return groups(m, ns)
    }

    static func allMatches(_ re: NSRegularExpression, _ s: String) -> [[String?]] {
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { groups($0, ns) }
    }

    private static func groups(_ m: NSTextCheckingResult, _ ns: NSString) -> [String?] {
        (0..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
    }

    static func test(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    /// `[#@]Title` not followed by another tag character (web refMatches' tagRe); nil when the
    /// title can't be a tag (spaces etc.).
    private static func tagRegex(for title: String) -> NSRegularExpression? {
        guard !title.isEmpty, test(tagTitleRE, title) else { return nil }
        return try? NSRegularExpression(
            pattern: "[#@]" + NSRegularExpression.escapedPattern(for: title) + #"(?![\p{L}\p{N}_\-/])"#)
    }

    private static let monthsLong = ["January", "February", "March", "April", "May", "June", "July",
                                     "August", "September", "October", "November", "December"]
    private static let fields = "is|has|text|highlight|attr|changed|created|in|on|link|namespace|date-before|date-after|day-of-week|date"

    private static let queryRE = re(#"\{\{query:([\s\S]*)\}\}"#)
    private static let hintRE = re(#"\{(?:view|group|sort|cols)\s*:[^}]*\}"#, [.caseInsensitive])
    private static let viewRE = re(#"\{view:\s*(list|table|board|kanban|calendar)\s*\}"#, [.caseInsensitive])
    private static let groupRE = re(#"\{group\s*:\s*([^}]*)\}"#, [.caseInsensitive])
    private static let colsRE = re(#"\{cols\s*:\s*([^}]*)\}"#, [.caseInsensitive])
    private static let tokenRE = re(
        #"\{(and|or|not|between)\s*:"# +
        #"|\{("# + fields + #")\s*:\s*([^}]*)\}"# +
        #"|(\})"# +
        ##"|<a[^>]*href="#/n/([A-Za-z0-9]+)"[^>]*>[\s\S]*?</a>"## +
        #"|\[\[([^\]]+)\]\]"# +
        #"|#\[\[([^\]]+)\]\]"# +
        #"|#([\p{L}\p{N}_][\p{L}\p{N}_\-/]*)"#)
    private static let attrRE = re(#"^([\p{L}\p{N}][\p{L}\p{N} _\-/]*?)::\s?([\s\S]*)$"#)
    private static let roamDateRE = re(
        #"^(January|February|March|April|May|June|July|August|September|October|November|December) (\d{1,2})(?:st|nd|rd|th), (\d{4})$"#)
    private static let tagTitleRE = re(#"^[\p{L}\p{N}_][\p{L}\p{N}_\-/]*$"#)
    private static let hasTagRE = re(#"[#@][A-Za-z0-9_]"#)
    private static let highlightRE = re(#"class="[^"]*hl-"#)
    private static let durationRE = re(#"^(\d+)([dhwm])$"#)
    private static let hrefRE = re(#"href="([^"]*)""#, [.caseInsensitive])
    private static let datetimeRE = re(#"datetime="(\d{4}-\d{2}-\d{2})(?:/(\d{4}-\d{2}-\d{2}))?"#)
    private static let nodeLinkRE = re(#"#/n/([A-Za-z0-9]+)"#)
    private static let isoRE = re(#"^\d{4}-\d{2}-\d{2}$"#)
    private static let rangeSepRE = re(#"^(.*\S)\s*[-–]\s*(\S.*)$"#)
    private static let monthAlt = "(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)"
    private static let nlIn = re(#"(?:^|\s)in\s+(\d+|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)\s+(day|days|week|weeks|month|months|year|years)$"#)
    private static let nlRel = re(#"(?:^|\s)(next|last|this)\s+(week|month|year)$"#)
    private static let nlNextWd = re(#"(?:^|\s)next\s+(sun|mon|tue|wed|thu|fri|sat)[a-z]*$"#)
    private static let nlWd = re(#"(?:^|\s)(sun|mon|tue|wed|thu|fri|sat)(?:day|sday|nesday|rsday|urday)?$"#)
    private static let nlMonDay = re(#"(?:^|\s)"# + monthAlt + #"[a-z]*\.?\s+(\d{1,2})(?:,?\s*(\d{4}))?$"#)
    private static let nlDayMon = re(#"(?:^|\s)(\d{1,2})\s+"# + monthAlt + #"[a-z]*\.?(?:\s+(\d{4}))?$"#)
    private static let nlISO = re(#"(?:^|\s)(\d{4})-(\d{1,2})-(\d{1,2})$"#)
    private static let nlSlash = re(#"(?:^|\s)(\d{1,2})/(\d{1,2})(?:/(\d{2,4}))?$"#)
    private static let nlToday = re(#"(?:^|\s)(today|tonight)$"#)
    private static let nlTomorrow = re(#"(?:^|\s)(tomorrow|tmrw|tmr)$"#)
    private static let nlYesterday = re(#"(?:^|\s)(yesterday|yest)$"#)
}
