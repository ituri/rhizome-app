import SwiftUI
import RhizomeKit

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// Top-level router: resume a session, otherwise sign in, otherwise show the
/// native outline.
struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var showCapture = false
    @State private var captureText = ""
    @State private var templateAnswers: [String] = []
    @State private var syncSheetHeight: CGFloat = 380

    var body: some View {
        switch model.phase {
        case .loading:
            ProgressView()
                .controlSize(.large)
                .tint(.secondary)
        case .signedOut:
            SignInView()
        case .ready:
            TabView {
                Tab("Journal", systemImage: "calendar") { JournalView() }
                Tab("Pages", systemImage: "doc.text") { PagesView() }
                Tab("Assets", systemImage: "photo.on.rectangle") { AssetsView() }
                Tab("Search", systemImage: "magnifyingglass", role: .search) { SearchView() }
            }
            // iOS 26: the tab bar shrinks to a small pill while you scroll down and comes back on
            // scrolling up — the system's own way to give content more room (HIG, Tab bars).
            .tabBarMinimizeBehavior(.onScrollDown)
            .overlay { if model.appLock && model.locked { LockView() } }
            // widget deep link (rhizome://capture) → the same quick-capture sheet as the + button,
            // available whichever tab is showing. onAppear covers a cold launch by the widget.
            .alert("Capture to today", isPresented: $showCapture) {
                TextField("Note", text: $captureText)
                Button("Add") {
                    let text = captureText; captureText = ""
                    Task { await model.captureToday(text) }
                }
                Button("Cancel", role: .cancel) { captureText = "" }
            }
            // `/` → Template: … with <%INPUT:…%> questions — one field per question
            .alert("Insert template", isPresented: Binding(
                get: { model.templateRequest != nil },
                set: { if !$0 { model.templateRequest = nil } })) {
                if let req = model.templateRequest {
                    ForEach(req.questions.indices, id: \.self) { i in
                        TextField(TemplateVars.unescape(req.questions[i]).isEmpty ? "Answer" : TemplateVars.unescape(req.questions[i]),
                                  text: Binding(get: { templateAnswers[safe: i] ?? "" },
                                                set: { v in
                                                    while templateAnswers.count <= i { templateAnswers.append("") }
                                                    templateAnswers[i] = v
                                                }))
                    }
                    Button("Insert") {
                        var inputs: [String: String] = [:]
                        for (i, q) in req.questions.enumerated() { inputs[q] = templateAnswers[safe: i] ?? "" }
                        templateAnswers = []
                        model.insertTemplate(req.templateID, at: req.targetID, inputs: inputs)
                    }
                    Button("Cancel", role: .cancel) { templateAnswers = []; model.templateRequest = nil }
                }
            } message: {
                if let req = model.templateRequest, req.questions.count == 1 {
                    Text(TemplateVars.unescape(req.questions[0]))
                }
            }
            // tapping the toolbar cloud (SyncIndicator) — a sheet from the root, because a
            // popover anchored inside a toolbar item never presented on iOS 26
            .sheet(isPresented: Binding(get: { model.showSyncStats },
                                        set: { model.showSyncStats = $0 })) {
                // as tall as its content: measured, then used as the sheet's only detent
                SyncStatsView()
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { syncSheetHeight = $0 }
                    .presentationDetents([.height(syncSheetHeight)])
                    .presentationDragIndicator(.visible)
            }
            .onChange(of: model.pendingCapture) { _, want in if want { consumeCapture() } }
            .onAppear { if model.pendingCapture { consumeCapture() } }
        }
    }

    private func consumeCapture() {
        model.pendingCapture = false
        showCapture = true
    }
}

/// Covers the app until the user passes Face ID / Touch ID (or the device passcode).
struct LockView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack {
            Color.rzPaper.ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "lock.fill").font(.system(size: 44)).foregroundStyle(Color.rzInkFaint)
                Text("Rhizome is locked").font(.rz(18, .semibold)).foregroundStyle(Color.rzInk)
                Button("Unlock") { Task { await model.unlock() } }
                    .buttonStyle(.borderedProminent)
            }
        }
        .task { await model.unlock() }
    }
}
