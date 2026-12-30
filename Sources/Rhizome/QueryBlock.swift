import SwiftUI
import RhizomeKit

/// A live `{{query:…}}` block, web parity (pages.js `buildQueryResults`): the results render
/// under the bullet as a list grouped by page (default), a table, a board or a month calendar,
/// chosen by a `{view:…}` hint. The engine lives in RhizomeKit (`LiveQueryEngine`); the result
/// is cached per doc revision in `AppModel.liveQuery`, so scrolling and typing elsewhere don't
/// re-run it. Tapping a result opens it like a node link.
struct QueryBlockView: View {
    let id: String
    let text: String
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL

    var body: some View {
        let r = model.liveQuery(id, text: text)
        VStack(alignment: .leading, spacing: 6) {
            switch r.status {
            case .invalid:
                note("Invalid query.")
            case .unsupported(let filters):
                note("Not supported in the app: \(filters.joined(separator: ", ")). Open this query in the web app.")
            case .ok:
                Text(r.summary)
                    .font(.rz(12, .semibold))
                    .foregroundStyle(Color.rzInkFaint)
                if r.ids.isEmpty {
                    note("No matches.")
                } else {
                    switch r.view {
                    case .list: listView(r.groups)
                    case .table: if let t = r.table { tableView(t) }
                    case .board: boardView(r.columns)
                    case .calendar: if let c = r.calendar { calendarView(c) }
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: helpers

    private func note(_ s: String) -> some View {
        Text(s).font(.rz(13)).foregroundStyle(Color.rzInkFaint)
    }

    private func open(_ target: String) {
        if let url = URL(string: "rhizome://n/\(target)") { openURL(url) }
    }

    /// A mirror shows its target's content (web `contentIdOf`).
    private func content(_ rid: String) -> String {
        let doc = model.doc
        if let t = doc?.nodes[rid]?.mirror, doc?.nodes[t] != nil { return doc?.nodes[t]?.text ?? "" }
        return doc?.nodes[rid]?.text ?? ""
    }

    private func rich(_ rid: String, size: Double? = nil) -> Text {
        let s = size ?? model.fontSize
        return Text(RichText.attributed(content(rid), doc: model.doc, size: s))
            .font(.rzFixed(s))
    }

    // MARK: list (grouped by page, like the references list)

    @ViewBuilder
    private func listView(_ groups: [LiveQueryGroup]) -> some View {
        ForEach(groups) { g in
            VStack(alignment: .leading, spacing: 4) {
                Button { open(g.pageID) } label: {
                    Text(g.title)
                        .font(.rz(14, .semibold))
                        .foregroundStyle(Color.rzRefPage)
                        .multilineTextAlignment(.leading)
                }
                .buttonStyle(.plain)
                ForEach(g.rows) { row in
                    Button { open(row.id) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            if !row.crumbs.isEmpty {
                                Text(row.crumbs.joined(separator: " › "))
                                    .font(.rz(11.5))
                                    .foregroundStyle(Color.rzInkFaint)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                            rich(row.id)
                                .foregroundStyle(Color.rzInk)
                                .lineLimit(4)
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 10)
                        .background(Color.rzTint, in: RoundedRectangle(cornerRadius: model.skin == .roam ? 3 : 4))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 2)
        }
    }

    // MARK: table (Text | Page | Date | attribute columns), scrolls sideways

    private static let textWidth: CGFloat = 200
    private static let pageWidth: CGFloat = 130
    private static let dateWidth: CGFloat = 92
    private static let attrWidth: CGFloat = 120

    private func cell<C: View>(_ width: CGFloat, @ViewBuilder _ content: () -> C) -> some View {
        content()
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(width: width, alignment: .topLeading)
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .border(Color.rzLine, width: 0.5)
    }

    private func headCell(_ title: String, _ width: CGFloat) -> some View {
        cell(width) {
            Text(title).font(.rz(12, .semibold)).foregroundStyle(Color.rzInkSoft).lineLimit(1)
        }
        .background(Color.rzLineSoft)
    }

    private func tableView(_ t: LiveQueryTable) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    headCell("Text", Self.textWidth)
                    headCell("Page", Self.pageWidth)
                    headCell("Date", Self.dateWidth)
                    ForEach(Array(t.columns.enumerated()), id: \.offset) { _, c in headCell(c, Self.attrWidth) }
                }
                .fixedSize(horizontal: false, vertical: true)
                ForEach(t.rows) { row in
                    HStack(spacing: 0) {
                        cell(Self.textWidth) {
                            Button { open(row.id) } label: {
                                rich(row.id, size: 14).foregroundStyle(Color.rzInk)
                                    .lineLimit(4).multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        cell(Self.pageWidth) {
                            Button { open(row.pageID) } label: {
                                Text(row.pageTitle).font(.rz(13)).foregroundStyle(Color.rzRefPage)
                                    .lineLimit(2).multilineTextAlignment(.leading)
                            }
                            .buttonStyle(.plain)
                        }
                        cell(Self.dateWidth) {
                            Text(row.date).font(.rz(12)).foregroundStyle(Color.rzInkFaint).monospacedDigit()
                        }
                        ForEach(Array(row.cells.enumerated()), id: \.offset) { _, v in
                            cell(Self.attrWidth) {
                                Text(v).font(.rz(13)).foregroundStyle(Color.rzInk).lineLimit(3)
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .border(Color.rzLine, width: 0.5)
        }
    }

    // MARK: board (a column per page, or per `{group:Key}` value), scrolls sideways

    private func boardView(_ columns: [LiveQueryColumn]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(columns) { col in
                    VStack(alignment: .leading, spacing: 6) {
                        let head = Text("\(col.title) (\(col.ids.count))")
                            .font(.rz(13, .semibold))
                            .lineLimit(2)
                        if let pid = col.pageID {
                            Button { open(pid) } label: { head.foregroundStyle(Color.rzRefPage) }
                                .buttonStyle(.plain)
                        } else {
                            head.foregroundStyle(Color.rzInkSoft)
                        }
                        ForEach(col.ids, id: \.self) { rid in
                            Button { open(rid) } label: {
                                rich(rid, size: 14)
                                    .foregroundStyle(Color.rzInk)
                                    .lineLimit(6)
                                    .multilineTextAlignment(.leading)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.rzRaised, in: RoundedRectangle(cornerRadius: 6))
                                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.rzLine, lineWidth: 0.5))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(8)
                    .frame(width: 220, alignment: .topLeading)
                    .background(Color.rzLineSoft, in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    // MARK: calendar (one month, the earliest result's)

    private func monthTitle(_ c: LiveQueryCalendar) -> String {
        var comps = DateComponents()
        comps.year = c.year; comps.month = c.month; comps.day = 1
        guard let d = Calendar(identifier: .gregorian).date(from: comps) else { return "\(c.year)-\(c.month)" }
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMMyyyy")
        return f.string(from: d)
    }

    private func calendarView(_ c: LiveQueryCalendar) -> some View {
        let dow = ["Su", "Mo", "Tu", "We", "Th", "Fr", "Sa"]
        var cells: [Int?] = Array(repeating: nil, count: c.lead) + (1...max(c.days, 1)).map { Optional($0) }
        while cells.count % 7 != 0 { cells.append(nil) }
        let weeks = cells.count / 7
        return VStack(alignment: .leading, spacing: 4) {
            Text(monthTitle(c))
                .font(.rz(14, .semibold))
                .foregroundStyle(Color.rzInk)
            HStack(spacing: 0) {
                ForEach(0..<7, id: \.self) { i in
                    Text(dow[(c.weekStart + i) % 7])
                        .font(.rz(10, .semibold))
                        .foregroundStyle(Color.rzInkFaint)
                        .frame(maxWidth: .infinity)
                }
            }
            VStack(spacing: 0) {
                ForEach(0..<weeks, id: \.self) { w in
                    HStack(spacing: 0) {
                        ForEach(0..<7, id: \.self) { i in dayCell(cells[w * 7 + i], c) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .border(Color.rzLine, width: 0.5)
            if c.undated > 0 {
                Text("\(c.undated) without a date")
                    .font(.rz(12))
                    .foregroundStyle(Color.rzInkFaint)
            }
        }
    }

    private func dayCell(_ day: Int?, _ c: LiveQueryCalendar) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let day {
                Text("\(day)").font(.rz(10)).foregroundStyle(Color.rzInkFaint)
                ForEach(c.byDay[day] ?? [], id: \.self) { rid in
                    Button { open(rid) } label: {
                        Text(c.labels[rid] ?? "")
                            .font(.rz(9))
                            .foregroundStyle(Color.rzInk)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.rzTint, in: RoundedRectangle(cornerRadius: 3))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(2)
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .border(Color.rzLine, width: 0.5)
    }
}
