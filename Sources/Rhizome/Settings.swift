import SwiftUI
import RhizomeKit

/// The toolbar sync-status glyph: spinner while saving, cloud when synced, a warning if the
/// last save failed. Tapping it opens a sheet with sync statistics and "Sync now".
struct SyncIndicator: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Button { model.showSyncStats = true } label: {
            // fixed frame: the glyph swaps between a spinner and images, and a tap target that
            // changes identity mid-tap is easy to miss
            glyph.frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .accessibilityLabel("Sync status")
    }

    @ViewBuilder private var glyph: some View {
        if model.isOffline {
            Image(systemName: "icloud.slash")
                .foregroundStyle(Color.rzInkFaint)
        } else {
            switch model.syncState {
            case .syncing:
                ProgressView().controlSize(.mini)
            case .error:
                Image(systemName: "exclamationmark.icloud").foregroundStyle(.orange)
            case .synced:
                Image(systemName: "checkmark.icloud").foregroundStyle(Color.rzInkFaint)
            }
        }
    }
}

/// Sync statistics shown from the toolbar cloud. Counters cover this app session.
struct SyncStatsView: View {
    @Environment(AppModel.self) private var model
    @State private var working = false

    private var status: (String, Color) {
        if model.isOffline { return ("Offline", .red) }
        switch model.syncState {
        case .synced: return ("Synced", .green)
        case .syncing: return ("Syncing…", .yellow)
        case .error: return ("Last save failed", .orange)
        }
    }

    var body: some View {
        // TimelineView keeps the "x min ago" labels fresh while the popover is open
        TimelineView(.periodic(from: .now, by: 5)) { ctx in
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Circle().fill(status.1).frame(width: 9, height: 9)
                    Text(status.0).font(.headline)
                    Spacer()
                    if let g = model.activeGraph { Text(g.name).font(.caption).foregroundStyle(.secondary) }
                }
                Divider()
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                    row("Pending changes", "\(model.pendingOpCount)")
                    row("Last save", ago(model.lastSyncAt, ctx.date))
                    row("Last fetch", ago(model.lastPullAt, ctx.date))
                    row("Live updates", model.liveConnected ? "connected" : "not connected")
                    row("From other devices", model.remoteUpdates == 0 ? "0"
                        : "\(model.remoteUpdates) · \(ago(model.lastRemoteAt, ctx.date))")
                    row("Sent", "\(model.sentOps) changes in \(model.sentBatches) requests")
                    if model.failedSends > 0 { row("Failed requests", "\(model.failedSends)") }
                    row("Server version", "v\(model.version)")
                    row("Session since", model.sessionStart.formatted(date: .omitted, time: .shortened))
                }
                .font(.callout)
                if let err = model.lastSyncError, model.syncState == .error || model.isOffline {
                    Text(err).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                Button {
                    working = true
                    Task { await model.syncNow(); working = false }
                } label: {
                    HStack {
                        if working { ProgressView().controlSize(.small) }
                        Text("Sync now")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(working)
            }
            .padding(.horizontal, 20)
            .padding(.top, 28)      // clear of the drag indicator
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .top)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).monospacedDigit()
        }
    }

    private func ago(_ date: Date?, _ now: Date) -> String {
        guard let date else { return "—" }
        let s = Int(now.timeIntervalSince(date))
        if s < 5 { return "just now" }
        if s < 60 { return "\(s) s ago" }
        if s < 3600 { return "\(s / 60) min ago" }
        return date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
    }
}

/// The Settings screen (presented as a sheet): account, server, graph, sync, sign-out.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    /// Connection indicator: green = up to date, yellow = syncing, red = last save failed / offline.
    private var syncDotColor: Color {
        switch model.syncState {
        case .synced: .green
        case .syncing: .yellow
        case .error: .red
        }
    }
    private var syncDotLabel: String {
        switch model.syncState {
        case .synced: "Synced"
        case .syncing: "Syncing"
        case .error: "Disconnected"
        }
    }

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                // ---- Account ----
                Section("Account") {
                    LabeledContent("User", value: model.user?.username ?? "—")
                    if model.user?.isAdmin == true {
                        LabeledContent("Role", value: "Admin")
                        NavigationLink("Server status") { ServerStatusView() }
                    }
                    NavigationLink("Change password") { ChangePasswordView() }
                    NavigationLink("Statistics") { StatisticsView() }
                    if let base = URL(string: model.serverURLString.trimmingCharacters(in: .whitespaces)), base.scheme != nil {
                        Link("Privacy policy", destination: base.appendingPathComponent("privacy"))
                    }
                }

                // ---- Connection (server + graph) ----
                Section {
                    HStack(spacing: 8) {
                        TextField("Server URL", text: $model.serverURLString)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        Circle()
                            .fill(syncDotColor)
                            .frame(width: 9, height: 9)
                            .accessibilityLabel(syncDotLabel)
                    }
                    Button("Reload from server") {
                        Task { await model.loadDoc(); dismiss() }
                    }
                    if let graph = model.activeGraph {
                        LabeledContent("Graph", value: graph.name)
                    }
                    if model.graphs.count > 1 {
                        ForEach(model.graphs) { graph in
                            Button {
                                Task { await model.selectGraph(graph.id); dismiss() }
                            } label: {
                                HStack {
                                    Text(graph.name)
                                    Spacer()
                                    if graph.id == model.activeGraphID {
                                        Image(systemName: "checkmark").foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .tint(.primary)
                        }
                    }
                } header: {
                    Text("Connection")
                } footer: {
                    if model.graphs.count > 1 { Text("Tap a graph to switch to it.") }
                }

                // ---- Customization (own sub-pages to keep this list short) ----
                Section {
                    NavigationLink("Appearance") { AppearanceSettingsView() }
                    NavigationLink("Behaviour") { BehaviourSettingsView() }
                }

                // ---- Uploads ----
                Section {
                    Stepper(value: $model.imageScalePercent, in: 20...100, step: 10) {
                        LabeledContent("Image size", value: "\(Int(model.imageScalePercent)) %")
                    }
                } header: {
                    Text("Uploads")
                } footer: {
                    Text("Downscale photos before upload to save space (100 % = full size).")
                }

                // ---- Security ----
                Section("Security") {
                    Toggle("Require Face ID / Touch ID", isOn: $model.appLock)
                }

                // ---- This device ----
                Section {
                    TextField("Device name", text: $model.deviceName)
                        .autocorrectionDisabled()
                } header: {
                    Text("This device")
                } footer: {
                    Text("Shown in the web app's page history, so you can tell which device made a change.")
                }

                // ---- Sign out ----
                Section {
                    Button("Sign out", role: .destructive) {
                        Task { await model.signOut(); dismiss() }
                    }
                    NavigationLink("Delete account") { DeleteAccountView() }
                        .foregroundStyle(.red)
                } footer: {
                    Text("Deleting your account permanently removes it and the graphs you own from the server.")
                }
            }
            .paperBackground()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

/// Appearance sub-page — theme, accent, text size/spacing and the editor-size options.
struct AppearanceSettingsView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Theme", selection: $model.theme) {
                    ForEach(AppTheme.allCases) { Text($0.label).tag($0) }
                }
                Picker("Skin", selection: $model.skin) {
                    ForEach(RZSkin.allCases) { Text($0.label).tag($0) }
                }
                Picker("Font", selection: $model.fontFamily) {
                    ForEach(RZFontChoice.allCases) { f in
                        Text(f.label).font(.rzFace(15, choice: f)).tag(f)   // each row in its own face
                    }
                }
                Picker("Accent", selection: $model.accent) {
                    ForEach(AccentChoice.allCases) { a in
                        HStack {
                            Circle().fill(rzAccentColor(a)).frame(width: 14, height: 14)
                            Text(a.label)
                        }.tag(a)
                    }
                }
                .disabled(model.skin == .roam)   // Roam pins links/tags/buttons to Blueprint blue
                Stepper(value: $model.fontSize, in: 12...28, step: 0.5) {
                    LabeledContent("Font size", value: String(format: "%.1f pt", model.fontSize))
                }
                Stepper(value: $model.lineSpacing, in: 0...14, step: 0.5) {
                    LabeledContent("Line spacing", value: String(format: "%.1f pt", model.lineSpacing))
                }
                Toggle("Scale with system text size", isOn: $model.scaleWithSystem)
                Toggle("Enlarge the line you're editing", isOn: $model.enlargeActiveLine)
                // Live preview of size, spacing, typeface and skin (title, link brackets, tag
                // pill) — rendered by the outline's real display view, so pills and underlines
                // look exactly as they will in the outline. The page link is written as a resolved
                // `<a href="#/n/…">` so it previews in the skin's real link colour. Not
                // hit-testable: it's a sample, not something to navigate to.
                VStack(alignment: .leading, spacing: 6) {
                    Text("July 29th, 2026").font(.rzTitle(model.fontSize)).lineLimit(1).minimumScaleFactor(0.5)
                        .foregroundStyle(Color.rzInk)
                    RichTextDisplay(
                        raw: ##"The quick #brown fox jumps over the <a href="#/n/preview">lazy dog</a>."##,
                        doc: nil, size: model.fontSize, baseColor: RichEditor.ink,
                        interactive: false
                    )
                }
                .allowsHitTesting(false)
                Button("Reset to defaults", role: .destructive) { model.resetDesign() }
            } footer: {
                Text("Skin: Paper is the app's warm look, Roam matches the web — the BlueprintJS palette (white paper, cool greys) with links, tags and buttons pinned to Roam blue, 14 pt at a 1.5 line height, big Inter titles and [[bracketed]] links. Picking a skin applies its type scale; size and spacing stay adjustable. Scaling follows the iOS text size for editing and resting text alike.")
            }
        }
        .paperBackground()
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Behaviour sub-page — capture, haptics, location, and links to the toolbar / dictation language.
struct BehaviourSettingsView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Add timestamp to notes", isOn: $model.captureTimestamp)
                Toggle("Timestamp #Log entries", isOn: $model.logTimestamp)
                LabeledContent("Capture bullet") {
                    TextField("Inbox", text: $model.captureBullet)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.words)
                        .submitLabel(.done)
                }
                Toggle("Haptic feedback", isOn: $model.haptics)
                Toggle("Resolve location address", isOn: $model.geoResolveAddress)
                NavigationLink {
                    DictationLanguageView()
                } label: {
                    LabeledContent("Dictation language", value: model.dictationLanguageLabel)
                }
                NavigationLink("Editor toolbar") { EditorToolbarView() }
            } footer: {
                Text("Timestamped notes are prefixed with the time like the r command — this preference is shared with the web app and your other devices. Quick capture (the + button, the share sheet and the Home Screen widget) files notes under the “Capture bullet” in today’s journal — “Inbox” by default. With “Resolve location address” on, a tap of the location button reverse-geocodes a new tag to its street address; off keeps the raw coordinates. Long-press the button to choose either way for a single tag.")
            }
        }
        .paperBackground()
        .navigationTitle("Behaviour")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Change the signed-in account's password (POST /api/account/password).
struct ChangePasswordView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var current = ""
    @State private var next = ""
    @State private var confirm = ""
    @State private var error: String?
    @State private var busy = false

    private var valid: Bool { !current.isEmpty && next.count >= 6 && next == confirm }

    var body: some View {
        Form {
            Section {
                SecureField("Current password", text: $current)
                SecureField("New password", text: $next)
                SecureField("Confirm new password", text: $confirm)
            } footer: {
                if let error { Text(error).foregroundStyle(.red) }
                else if !next.isEmpty && next.count < 6 { Text("New password must be at least 6 characters.") }
                else if !confirm.isEmpty && next != confirm { Text("Passwords don't match.") }
            }
            Section {
                Button {
                    busy = true; error = nil
                    Task {
                        let e = await model.changePassword(current: current, next: next)
                        busy = false
                        if let e { error = e } else { dismiss() }
                    }
                } label: {
                    if busy { ProgressView() } else { Text("Change password") }
                }
                .disabled(!valid || busy)
            }
        }
        .paperBackground()
        .navigationTitle("Change password")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Storage usage + the applicable quota for the signed-in user (GET /api/me/stats).
struct StatisticsView: View {
    @Environment(AppModel.self) private var model
    @State private var stats: RStats?
    @State private var loading = true

    static func fmt(_ n: Int) -> String {
        let d = Double(n)
        if n < 1_000 { return "\(n) B" }
        if n < 1_000_000 { return String(format: "%.1f KB", d / 1e3) }
        if n < 1_000_000_000 { return String(format: "%.1f MB", d / 1e6) }
        return String(format: "%.2f GB", d / 1e9)
    }

    var body: some View {
        Form {
            Section("Sync") {
                LabeledContent("Last sync") {
                    Text(model.lastSyncAt.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "—")
                        .foregroundStyle(.secondary)
                }
            }
            if let s = stats {
                Section("Usage") {
                    LabeledContent("Pages", value: "\(s.pages)")
                    LabeledContent("Notes", value: Self.fmt(s.noteBytes))
                    LabeledContent("Images & files", value: Self.fmt(s.fileBytes))
                    LabeledContent("Total", value: Self.fmt(s.totalBytes))
                }
                if s.quotaBytes > 0 {
                    Section("Storage quota") { QuotaBar(stats: s) }
                } else {
                    Section { Text("No storage limit set.").foregroundStyle(.secondary) }
                }
            } else if loading {
                Section { HStack { Spacer(); ProgressView(); Spacer() } }
            } else {
                Section { Text("Could not load statistics.").foregroundStyle(.secondary) }
            }
        }
        .paperBackground()
        .navigationTitle("Statistics")
        .navigationBarTitleDisplayMode(.inline)
        .task { stats = await model.fetchStats(); loading = false }
        .refreshable { stats = await model.fetchStats() }
    }
}

private struct QuotaBar: View {
    let stats: RStats
    var body: some View {
        let pct = Double(stats.totalBytes) / Double(max(1, stats.quotaBytes)) * 100
        let hardPct = 100 + Double(stats.tolerancePct)
        let color: Color = pct <= 100 ? .rzAccent : (pct <= hardPct ? .orange : .red)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(String(format: pct < 10 ? "%.1f%% used" : "%.0f%% used", pct))
                Spacer()
                Text("\(StatisticsView.fmt(stats.totalBytes)) / \(StatisticsView.fmt(stats.quotaBytes))")
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.2))
                    Capsule().fill(color).frame(width: geo.size.width * min(1, pct / 100))
                }
            }
            .frame(height: 10)
            if pct > hardPct {
                Text("Storage full — new uploads are blocked until you free space.")
                    .font(.caption).foregroundStyle(.red)
            } else if pct > 100 {
                Text("Over your quota — within the \(stats.tolerancePct)% grace. Free space soon.")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Admin-only server status: uptime, last update, CPU/RAM/disk load, storage footprint and the
/// health of each dependency. Backed by `GET /api/admin/status`.
struct ServerStatusView: View {
    @Environment(AppModel.self) private var model
    @State private var status: RServerStatus?
    @State private var loading = true

    static func bytes(_ n: Double) -> String {
        if n < 1_000 { return "\(Int(n)) B" }
        if n < 1_000_000 { return String(format: "%.1f KB", n / 1e3) }
        if n < 1_000_000_000 { return String(format: "%.1f MB", n / 1e6) }
        return String(format: "%.2f GB", n / 1e9)
    }

    static func uptime(_ sec: Double) -> String {
        let s = Int(sec), d = s / 86_400, h = (s % 86_400) / 3_600, m = (s % 3_600) / 60
        var out = ""
        if d > 0 { out += "\(d)d " }
        if d > 0 || h > 0 { out += "\(h)h " }
        return out + "\(m)m"
    }

    static func date(_ ms: Double?) -> String {
        guard let ms else { return "—" }
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short
        return f.string(from: Date(timeIntervalSince1970: ms / 1000))
    }

    var body: some View {
        Form {
            if let s = status {
                let usedMem = s.memory.systemTotal - s.memory.systemFree
                let memPct = s.memory.systemTotal > 0 ? usedMem / s.memory.systemTotal * 100 : 0

                Section("Runtime") {
                    LabeledContent("Uptime", value: Self.uptime(s.uptimeSec))
                    LabeledContent("Last update", value: Self.date(s.lastUpdate))
                    LabeledContent("Version", value: s.version)
                    LabeledContent("Node", value: s.node)
                    LabeledContent("Host", value: s.hostname)
                    LabeledContent("Platform", value: s.platform)
                }

                Section("Load") {
                    MeterRow(label: "CPU",
                             pct: s.cpu.loadPct ?? 0,
                             detail: "\(s.cpu.loadPct.map { String(format: "%.0f%%", $0) } ?? "—") · \(s.cpu.cores) cores")
                    if !s.cpu.model.isEmpty {
                        Text(s.cpu.model).font(.caption).foregroundStyle(.secondary)
                    }
                    MeterRow(label: "RAM",
                             pct: memPct,
                             detail: "\(Self.bytes(usedMem)) / \(Self.bytes(s.memory.systemTotal))")
                    LabeledContent("App memory", value: Self.bytes(s.memory.rss))
                    if let disk = s.disk {
                        MeterRow(label: "Disk",
                                 pct: disk.total > 0 ? disk.used / disk.total * 100 : 0,
                                 detail: "\(Self.bytes(disk.free)) free of \(Self.bytes(disk.total))")
                    }
                }

                Section("Storage") {
                    LabeledContent("Data", value: Self.bytes(s.storage.dataBytes))
                    LabeledContent("Graphs", value: "\(s.storage.graphs)")
                    LabeledContent("Backups", value: "\(s.storage.backups.count) · \(Self.bytes(s.storage.backups.bytes))")
                    if let newest = s.storage.backups.newest {
                        LabeledContent("Newest backup", value: Self.date(newest))
                    }
                }

                Section("Dependencies") {
                    ForEach(s.health) { h in
                        HStack(spacing: 10) {
                            Image(systemName: h.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(h.ok ? .green : .red)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(h.name)
                                Text(h.detail).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } else if loading {
                Section { HStack { Spacer(); ProgressView(); Spacer() } }
            } else {
                Section { Text("Could not load server status.").foregroundStyle(.secondary) }
            }
        }
        .paperBackground()
        .navigationTitle("Server status")
        .navigationBarTitleDisplayMode(.inline)
        .task { status = await model.fetchServerStatus(); loading = false }
        .refreshable { status = await model.fetchServerStatus() }
    }
}

private struct MeterRow: View {
    let label: String
    let pct: Double
    let detail: String
    var body: some View {
        let p = max(0, min(100, pct))
        let color: Color = p >= 90 ? .red : (p >= 75 ? .orange : .rzAccent)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label)
                Spacer()
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.2))
                    Capsule().fill(color).frame(width: geo.size.width * (p / 100))
                }
            }
            .frame(height: 8)
        }
        .padding(.vertical, 2)
    }
}

/// Permanently delete the signed-in account (DELETE /api/account). Requires the password
/// and an explicit confirmation, since it also removes the graphs the user owns.
struct DeleteAccountView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var confirming = false
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        Form {
            Section {
                Text("This permanently deletes your account and the graphs you own, including all their notes and files. This cannot be undone.")
                    .foregroundStyle(.secondary)
            }
            Section {
                SecureField("Password", text: $password)
            } footer: {
                if let error { Text(error).foregroundStyle(.red) }
            }
            Section {
                Button(role: .destructive) {
                    confirming = true
                } label: {
                    if busy { ProgressView() } else { Text("Delete account") }
                }
                .disabled(password.isEmpty || busy)
            }
        }
        .paperBackground()
        .navigationTitle("Delete account")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete your account?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Delete account", role: .destructive) {
                busy = true; error = nil
                Task {
                    let e = await model.deleteAccount(password: password)
                    busy = false
                    if let e { error = e } else { dismiss() }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This cannot be undone.")
        }
    }
}

/// Add / remove / reorder the editor keyboard toolbar's buttons.
struct EditorToolbarView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        List {
            Section {
                ForEach(model.editorTools) { tool in
                    Label(tool.label, systemImage: tool.icon)
                }
                .onMove { from, to in model.editorTools.move(fromOffsets: from, toOffset: to) }
                .onDelete { model.editorTools.remove(atOffsets: $0) }
            } header: {
                Text("In toolbar")
            } footer: {
                Text("Drag to reorder, swipe to remove. Shown left of Done while you edit a bullet.")
            }
            if !model.availableTools.isEmpty {
                Section("Available") {
                    ForEach(model.availableTools) { tool in
                        Button {
                            model.editorTools.append(tool)
                        } label: {
                            HStack {
                                Label(tool.label, systemImage: tool.icon)
                                Spacer()
                                Image(systemName: "plus.circle").foregroundStyle(Color.rzAccent)
                            }
                        }
                        .tint(.primary)
                    }
                }
            }
            Section {
                Button("Restore defaults", role: .destructive) {
                    model.editorTools = EditorTool.defaultOrder
                }
            }
        }
        .paperBackground()
        .navigationTitle("Editor toolbar")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { EditButton() }
    }
}

/// Pick the language used for audio-note dictation: Automatic (follow the device's preferred
/// languages) or one of the on-device transcriber's supported languages.
struct DictationLanguageView: View {
    @Environment(AppModel.self) private var model
    @State private var locales: [Locale] = []
    @State private var loading = true

    var body: some View {
        List {
            Section {
                row(title: "Automatic", id: nil, subtitle: "Follows your preferred languages")
            }
            Section {
                if loading {
                    HStack { Spacer(); ProgressView(); Spacer() }
                } else {
                    ForEach(locales, id: \.identifier) { loc in
                        row(title: Dictation.displayName(for: loc), id: loc.identifier(.bcp47), subtitle: nil)
                    }
                }
            } header: {
                Text("Languages")
            } footer: {
                Text("On-device transcription. A language downloads its model the first time you use it.")
            }
        }
        .paperBackground()
        .navigationTitle("Dictation language")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            locales = await Dictation.supportedLocales()
            loading = false
        }
    }

    private func row(title: String, id: String?, subtitle: String?) -> some View {
        Button {
            model.dictationLocaleID = id
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let subtitle { Text(subtitle).font(.rz(12)).foregroundStyle(.secondary) }
                }
                Spacer()
                if model.dictationLocaleID == id {
                    Image(systemName: "checkmark").foregroundStyle(Color.rzAccent)
                }
            }
        }
        .tint(.primary)
    }
}
