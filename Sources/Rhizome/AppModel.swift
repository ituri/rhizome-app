import Foundation
import Observation
import SwiftUI
import UIKit
import Network
import CoreLocation
import LocalAuthentication
import CryptoKit
import AuthenticationServices
import WidgetKit
import RhizomeKit

/// What a `[[` / `((` autocomplete is currently linking to.
enum LinkKind { case page, block, tag }

/// One suggestion in the `[[` (page) / `((` (block) / `#` (tag) autocomplete list.
struct LinkSuggestion: Identifiable, Hashable {
    let id: String       // target node id, a tag string, or "__create__" for a new page
    let title: String
    let isCreate: Bool
    var count: Int = 0    // linked-reference / usage count shown on the chip (Roam-style)
}

/// One entry in the `/` slash command menu (block types + quick actions), mirroring the
/// desktop's caret slash popup.
struct SlashCommand: Identifiable {
    let id: String              // stable key, also used for matching
    let label: String
    let icon: String           // SF Symbol
    let run: @MainActor () -> Void
}

/// Observable app state: server URL, the signed-in user, their graphs, and the
/// currently loaded outline. The session lives in URLSession's cookie storage, so
/// `bootstrap()` can silently resume a previous login.
@MainActor
@Observable
final class AppModel {
    enum Phase: Equatable {
        case loading        // checking for an existing session
        case signedOut
        case ready
    }

    var phase: Phase = .loading
    var serverURLString: String {
        didSet {
            UserDefaults.standard.set(serverURLString, forKey: "serverURL")
            AppGroup.setServerURL(serverURLString)   // let the Share Extension reach the same server
        }
    }
    var user: RUser?
    var graphs: [RGraph] = []
    var activeGraphID: String? {
        didSet { UserDefaults.standard.set(activeGraphID, forKey: "activeGraphID") }
    }
    var doc: RDoc?
    var version = 0
    var errorMessage: String?
    var busy = false
    var isOffline = false

    /// Prepend an `HH:mm` timestamp to captured notes, like the `r` command. Shared across
    /// devices for the account: applying a value pulled from the server doesn't push it back.
    private var applyingRemotePrefs = false
    var captureTimestamp: Bool {
        didSet {
            UserDefaults.standard.set(captureTimestamp, forKey: "captureTimestamp")
            AppGroup.setCaptureTimestamp(captureTimestamp)   // the Share Extension honours it too
            if !applyingRemotePrefs { pushPrefs() }
        }
    }

    /// Stamp new bullets under a `#Log` bullet with the local time (web parity). Shared
    /// across devices for the account, like `captureTimestamp`.
    var logTimestamp: Bool {
        didSet {
            UserDefaults.standard.set(logTimestamp, forKey: "logTimestamp")
            if !applyingRemotePrefs { pushPrefs() }
        }
    }

    /// The journal bullet quick-capture (and the widget) file notes under — default "Inbox".
    /// Device-local; also mirrored to the App Group so the widget shows the right bullet.
    var captureBullet: String {
        didSet {
            let v = captureBullet.trimmingCharacters(in: .whitespaces)
            if v.isEmpty { captureBullet = "Inbox"; return }   // never blank
            UserDefaults.standard.set(captureBullet, forKey: "captureBullet")
            AppGroup.setCaptureBullet(captureBullet)
            refreshWidgetSnapshot()
        }
    }

    /// Whether this server has an embedder — the Search tab drops its "Meaning" mode without one,
    /// rather than offering a mode that can only answer with an error. Servers older than the
    /// `/api/me` flag report nothing, and keep the old behaviour (offer it, explain on 501).
    var semanticAvailable = true

    /// Apply cross-device preferences and server capabilities fetched from the server
    /// (server value wins on load).
    private func applyPrefs(_ me: RMe) {
        semanticAvailable = me.semantic ?? true
        guard let p = me.prefs else { return }
        applyingRemotePrefs = true
        defer { applyingRemotePrefs = false }
        if let ts = p.captureTimestamp { captureTimestamp = ts }
        if let ls = p.logTimestamp { logTimestamp = ls }
    }

    /// Mirror the shared preferences up to the server (best-effort).
    private func pushPrefs() {
        guard let api, !isOffline else { return }
        let prefs = RPrefs(captureTimestamp: captureTimestamp, logTimestamp: logTimestamp)
        Task { try? await api.putPrefs(prefs) }
    }

    /// Human-readable name sent with edits, shown in the web app's page history.
    var deviceName: String {
        didSet { UserDefaults.standard.set(deviceName, forKey: "deviceName") }
    }

    /// Outline text size (pt). Mirrored into RichEditor so display + editor stay in sync.
    var fontSize: Double {
        didSet { UserDefaults.standard.set(fontSize, forKey: "fontSize"); RichEditor.fontSize = CGFloat(fontSize) }
    }

    /// Extra spacing between wrapped lines (pt).
    var lineSpacing: Double {
        didSet { UserDefaults.standard.set(lineSpacing, forKey: "lineSpacing"); RichEditor.lineSpacing = CGFloat(lineSpacing) }
    }

    /// Colour scheme: Light / Auto / Dark (mirrors the web app).
    var theme: AppTheme {
        didSet { UserDefaults.standard.set(theme.rawValue, forKey: "theme") }
    }

    /// Accent colour: Clay / Sage / Indigo / Ink (mirrors the web app).
    var accent: AccentChoice {
        didSet { UserDefaults.standard.set(accent.rawValue, forKey: "accent"); RZTheme.accent = accent }
    }

    /// Visual skin: Paper (warm) or Roam (cool BlueprintJS). Swaps the whole palette *and* the type
    /// scale; works with any theme (Light/Auto/Dark). Mirrors the web app's Roam custom-CSS theme.
    var skin: RZSkin {
        didSet {
            UserDefaults.standard.set(skin.rawValue, forKey: "skin")
            RZTheme.skin = skin
            if skin != oldValue { applyTypeScale() }   // 14/1.5 for Roam, 15.5/1.55 for Paper
            editorReload?()
        }
    }

    /// Typeface: Inter (the web's sans), Newsreader (its serif), the system font or a monospace —
    /// mirrors the web app's `[data-font]` options.
    var fontFamily: RZFontChoice {
        didSet {
            UserDefaults.standard.set(fontFamily.rawValue, forKey: "fontFamily")
            RZTheme.font = fontFamily
            if fontFamily != oldValue { lineSpacing = spacing(for: fontSize) }   // keep the line-height ratio
            editorReload?()
        }
    }

    /// Adopt the skin's type scale — the web CSS's font-size and line-height for that skin.
    private func applyTypeScale() {
        fontSize = skin.bodySize
        lineSpacing = spacing(for: skin.bodySize)
    }

    /// Extra leading (pt) that turns the typeface's natural line height into the web's
    /// `line-height` ratio for the active skin — SwiftUI/TextKit `lineSpacing` is additive.
    private func spacing(for size: Double) -> Double {
        let natural = Double(RichEditor.uiFont(size: CGFloat(size)).lineHeight)
        return (max(0, size * skin.lineHeight - natural) * 2).rounded() / 2
    }

    /// Downscale uploaded images to this percent of their original dimensions (100 = full size).
    var imageScalePercent: Double {
        didSet { UserDefaults.standard.set(imageScalePercent, forKey: "imageScalePercent") }
    }

    /// Haptic feedback on actions (done, delete, …).
    var haptics: Bool {
        didSet { UserDefaults.standard.set(haptics, forKey: "haptics"); Haptics.enabled = haptics }
    }

    /// Default for the location button: reverse-geocode a new geotag to its address.
    /// Long-press the button to invert this choice for a single tag. Persisted locally.
    var geoResolveAddress: Bool {
        didSet { UserDefaults.standard.set(geoResolveAddress, forKey: "geoResolveAddress") }
    }

    /// Dictation (audio note) language as a BCP-47 identifier, or nil = automatic (follow the
    /// device's preferred languages). Persisted locally.
    var dictationLocaleID: String? {
        didSet { UserDefaults.standard.set(dictationLocaleID, forKey: "dictationLocaleID") }
    }

    /// A readable label for the current dictation-language choice (for the Settings row).
    var dictationLanguageLabel: String {
        guard let id = dictationLocaleID else { return "Automatic" }
        return Locale.current.localizedString(forIdentifier: id) ?? id
    }

    /// Require Face ID / Touch ID to open the app.
    var appLock: Bool {
        didSet { UserDefaults.standard.set(appLock, forKey: "appLock"); if !appLock { locked = false } }
    }

    /// The editor keyboard toolbar's buttons, in order — user-customisable in Settings.
    var editorTools: [EditorTool] {
        didSet { UserDefaults.standard.set(editorTools.map(\.rawValue), forKey: "editorTools") }
    }
    /// Tools not currently in the toolbar (available to add).
    var availableTools: [EditorTool] { EditorTool.allCases.filter { !editorTools.contains($0) } }

    /// Scale the outline text with the iOS system text size (Dynamic Type). Applied inside
    /// RichEditor.uiFont, so the resting rows, the editor and the row heights scale together.
    var scaleWithSystem: Bool {
        didSet {
            UserDefaults.standard.set(scaleWithSystem, forKey: "scaleWithSystem")
            RichEditor.scaleWithSystem = scaleWithSystem
            editorReload?()
        }
    }

    /// On = the line you're editing renders a touch larger than the resting bullets (a subtle
    /// focus emphasis). Off = exactly the same size — display and editor share one font pipeline
    /// since the TextKit display rework, so 1.0 really is a pixel match. (The old 0.92 compensated
    /// for SwiftUI Text rendering smaller than the UITextView; that difference no longer exists.)
    var enlargeActiveLine: Bool {
        didSet {
            UserDefaults.standard.set(enlargeActiveLine, forKey: "enlargeActiveLine")
            RichEditor.editScale = enlargeActiveLine ? 1.08 : 1
            editorReload?()   // re-render the open editor so the change shows immediately
        }
    }

    /// Runtime lock state (not persisted): true while the app is waiting for biometric unlock.
    var locked = false

    /// Re-lock when the app goes to the background (if the lock is enabled).
    func lockIfEnabled() { if appLock { locked = true } }

    /// Prompt Face ID / Touch ID (or device passcode) to unlock.
    func unlock() async {
        guard locked else { return }
        let ctx = LAContext()
        ctx.localizedFallbackTitle = "Enter Passcode"
        var err: NSError?
        let policy: LAPolicy = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
            ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication
        if let ok = try? await ctx.evaluatePolicy(policy, localizedReason: "Unlock Rhizome"), ok {
            locked = false
        }
    }

    // Design defaults, shared with the Settings "reset" action.
    static let defaultFontSize = 15.5
    static let defaultLineSpacing = 1.0
    static let defaultTheme = AppTheme.auto
    static let defaultAccent = AccentChoice.clay
    static let defaultSkin = RZSkin.paper
    static let defaultFont = RZFontChoice.inter

    /// Restore the design settings (text size, spacing, theme, accent, skin, typeface) to their
    /// defaults. Skin last: it re-applies its own type scale when it changes.
    func resetDesign() {
        theme = Self.defaultTheme
        accent = Self.defaultAccent
        fontFamily = Self.defaultFont
        skin = Self.defaultSkin
        fontSize = Self.defaultFontSize
        lineSpacing = Self.defaultLineSpacing
    }

    init() {
        let saved = UserDefaults.standard.string(forKey: "serverURL")
        serverURLString = saved ?? "https://rhizome.syslinx.org"   // prefilled; editable on the sign-in screen
        activeGraphID = UserDefaults.standard.string(forKey: "activeGraphID")
        captureTimestamp = UserDefaults.standard.object(forKey: "captureTimestamp") as? Bool ?? true
        logTimestamp = UserDefaults.standard.object(forKey: "logTimestamp") as? Bool ?? true
        captureBullet = UserDefaults.standard.string(forKey: "captureBullet") ?? "Inbox"
        deviceName = UserDefaults.standard.string(forKey: "deviceName") ?? UIDevice.current.name
        fontSize = UserDefaults.standard.object(forKey: "fontSize") as? Double ?? Self.defaultFontSize
        lineSpacing = UserDefaults.standard.object(forKey: "lineSpacing") as? Double ?? Self.defaultLineSpacing
        theme = UserDefaults.standard.string(forKey: "theme").flatMap(AppTheme.init) ?? Self.defaultTheme
        accent = UserDefaults.standard.string(forKey: "accent").flatMap(AccentChoice.init) ?? Self.defaultAccent
        skin = UserDefaults.standard.string(forKey: "skin").flatMap(RZSkin.init) ?? Self.defaultSkin
        fontFamily = UserDefaults.standard.string(forKey: "fontFamily").flatMap(RZFontChoice.init) ?? Self.defaultFont
        imageScalePercent = UserDefaults.standard.object(forKey: "imageScalePercent") as? Double ?? 100
        haptics = UserDefaults.standard.object(forKey: "haptics") as? Bool ?? true
        geoResolveAddress = UserDefaults.standard.object(forKey: "geoResolveAddress") as? Bool ?? true
        dictationLocaleID = UserDefaults.standard.string(forKey: "dictationLocaleID")
        appLock = UserDefaults.standard.object(forKey: "appLock") as? Bool ?? false
        let scaleSys = UserDefaults.standard.object(forKey: "scaleWithSystem") as? Bool ?? false
        scaleWithSystem = scaleSys
        RichEditor.scaleWithSystem = scaleSys
        let enlarge = UserDefaults.standard.object(forKey: "enlargeActiveLine") as? Bool ?? true
        enlargeActiveLine = enlarge
        RichEditor.editScale = enlarge ? 1.08 : 1
        editorTools = (UserDefaults.standard.array(forKey: "editorTools") as? [String])?.compactMap(EditorTool.init) ?? EditorTool.defaultOrder
        RichEditor.fontSize = CGFloat(fontSize)
        RichEditor.lineSpacing = CGFloat(lineSpacing)
        RZTheme.accent = accent
        RZTheme.skin = skin
        RZTheme.font = fontFamily
        Haptics.enabled = haptics
        locked = appLock   // require an unlock on cold launch when the lock is on
    }

    var api: RhizomeAPI? {
        guard let url = URL(string: serverURLString.trimmingCharacters(in: .whitespaces)),
              url.scheme != nil else { return nil }
        return RhizomeAPI(baseURL: url)
    }

    var activeGraph: RGraph? {
        graphs.first { $0.id == activeGraphID } ?? graphs.first
    }

    /// On launch: if a session cookie is still valid, resume straight into the outline.
    func bootstrap() async {
        startNetworkMonitor()
        guard let api else { phase = .signedOut; return }
        do {
            let me = try await api.me()
            LocalStore.save(me, "me.json")
            isOffline = false
            if let u = me.user {
                applyPrefs(me)
                await adopt(user: u, graphs: me.graphs ?? [], api: api)
            } else {
                phase = .signedOut
            }
        } catch {
            // offline: resume from the last cached session + doc
            if let me = LocalStore.load(RMe.self, "me.json"), let u = me.user {
                isOffline = true
                semanticAvailable = me.semantic ?? true   // last known capability, from the cache
                await adopt(user: u, graphs: me.graphs ?? [], api: api)
            } else {
                phase = .signedOut
            }
        }
    }

    func signIn(username: String, password: String) async {
        guard let api else { errorMessage = "Enter a valid server URL"; return }
        busy = true; errorMessage = nil
        defer { busy = false }
        do {
            let user = try await api.login(username: username, password: password)
            let me = try await api.me()
            applyPrefs(me)
            await adopt(user: user, graphs: me.graphs ?? [], api: api)
        } catch {
            errorMessage = String(describing: error)
        }
    }

    /// The single-sign-on provider the entered server offers ("Pocket ID"), nil if none or unknown.
    var ssoName: String?

    /// Ask the entered server whether it offers single sign-on (shown as a second button).
    func refreshSignInOptions() async {
        guard let api else { ssoName = nil; return }
        ssoName = try? await api.signInOptions()
    }

    /// Single sign-on: the provider's page opens in a web authentication session (passkeys work
    /// there), the server sends back a single-use code, and the verifier generated here turns it
    /// into a normal session. `authenticate` is SwiftUI's WebAuthenticationSession.
    func signInWithSSO(_ authenticate: (URL) async throws -> URL) async {
        guard let api else { errorMessage = "Enter a valid server URL"; return }
        busy = true; errorMessage = nil
        defer { busy = false }
        let verifier = Self.randomToken()
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        do {
            let back = try await authenticate(api.oidcStartURL(challenge: challenge))
            let items = URLComponents(url: back, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if let err = items.first(where: { $0.name == "error" })?.value {
                errorMessage = Self.ssoError(err, name: ssoName ?? "single sign-on"); return
            }
            guard let code = items.first(where: { $0.name == "code" })?.value else {
                errorMessage = "Sign-in failed. Try again."; return
            }
            let user = try await api.oidcExchange(code: code, verifier: verifier)
            let me = try await api.me()
            applyPrefs(me)
            await adopt(user: user, graphs: me.graphs ?? [], api: api)
        } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
            return   // the user closed the sheet — not an error
        } catch {
            errorMessage = String(describing: error)
        }
    }

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URL
    }

    private static func ssoError(_ code: String, name: String) -> String {
        switch code {
        case "unlinked": "This \(name) account isn't linked to a Rhizome account yet. Sign in with your password once, then link it in the web app under Settings → Account."
        case "denied": "The sign-in was cancelled."
        case "locked": "This account is locked — try again later or ask an admin."
        case "expired": "The sign-in took too long. Try again."
        default: "Sign-in with \(name) failed. Try again or use your password."
        }
    }

    func signOut() async {
        stopEvents()
        if let api { try? await api.logout() }
        AppGroup.clearSession()   // stop the Share Extension posting after sign-out
        user = nil; graphs = []; doc = nil; version = 0
        phase = .signedOut
    }

    /// Change the account password. Returns nil on success, else an error message.
    func changePassword(current: String, next: String) async -> String? {
        guard let api else { return "No server configured." }
        do { try await api.changePassword(current: current, next: next); return nil }
        catch { return String(describing: error) }
    }

    /// Fetch usage statistics + the applicable storage quota (nil if unavailable/offline).
    func fetchStats() async -> RStats? {
        guard let api else { return nil }
        return try? await api.stats()
    }

    /// Admin-only: live server status. Returns nil for non-admins or on error.
    func fetchServerStatus() async -> RServerStatus? {
        guard let api else { return nil }
        return try? await api.serverStatus()
    }

    /// Permanently delete the account, then return to the signed-out state. Returns nil on
    /// success, else an error message.
    func deleteAccount(password: String) async -> String? {
        guard let api else { return "No server configured." }
        do {
            try await api.deleteAccount(password: password)
            stopEvents()
            AppGroup.clearSession()
            user = nil; graphs = []; doc = nil; version = 0
            phase = .signedOut
            return nil
        } catch { return String(describing: error) }
    }

    func selectGraph(_ id: String) async {
        persistDoc(now: true)  // flush this graph's snapshot before `doc` becomes another graph's
        persistOutbox()        // save the current graph's pending edits (under its id)
        activeGraphID = id
        loadOutbox()           // load the new graph's queue
        doc = nil              // force a fresh load (or cached) for the new graph
        await loadDoc()
        startEvents()
    }

    func loadDoc() async {
        guard let api, let graphID = activeGraph?.id else { return }
        busy = true; errorMessage = nil
        defer { busy = false }
        do {
            let response = try await api.doc(graphID: graphID)
            version = response.version
            // replay un-acked local edits onto the fresh server doc so they stay visible
            // (the authoritative merge still happens server-side via the idempotent ops)
            var merged = response.doc
            if !outbox.isEmpty { merged.apply(outbox) }
            doc = merged
            lastPullAt = Date()
            persistDoc(now: true)   // the offline snapshot is the doc we actually show
            reindex()
            isOffline = false
            ensureToday()   // create today's journal day if the server doesn't have it yet
            refreshWidgetSnapshot()   // publish today's capture bullet + items to the widget
            drain()   // network is up — flush any edits queued while offline
        } catch {
            isOffline = true
            lastSyncError = error.localizedDescription
            // cold offline boot: fall back to the cached doc (don't clobber a doc
            // we already have loaded with unsynced local edits)
            if doc == nil, let cached = LocalStore.load(RDocResponse.self, "doc-\(graphID).json") {
                version = cached.version
                var merged = cached.doc
                if !outbox.isEmpty { merged.apply(outbox) }   // show pending offline edits on cold boot too
                doc = merged
                reindex()
                ensureToday()   // offline cold boot on a new day: queue today's day for later sync
            }
        }
    }

    // MARK: - Editing

    private var clock = Clock()
    private(set) var parentMap: [String: String] = [:]
    var editingID: String?
    var editText = ""                 // live buffer for the row being edited
    @ObservationIgnored var suppressBlur = false   // a modal (link prompt) took focus — don't end editing
    var linkSuggestions: [LinkSuggestion] = []   // active [[ / (( autocomplete matches
    var linkSuggestKind: LinkKind?
    var slashCommands: [SlashCommand] = []       // active `/` slash-menu matches
    var locating = false                          // geo button is waiting for a fix
    var geoMessage: String?                       // transient status/diagnostic shown after a geo tap
    var notice: String?                           // generic transient alert (e.g. an upload/quota error)
    var pendingCapture = false                    // set by the widget deep link → shows the capture sheet
    @ObservationIgnored private let locationProvider = LocationProvider()
    private var flushTask: Task<Void, Never>?

    // The UITextView editor registers a callback so the keyboard bar's suggestion chips can
    // insert a link at the real caret. It also streams the serialized source back via onEditorText.
    @ObservationIgnored var editorInsert: (@MainActor (LinkSuggestion) -> Void)?
    func registerEditor(_ insert: @MainActor @escaping (LinkSuggestion) -> Void) { editorInsert = insert }

    // Re-render the active editor from `editText` (after the model changed it out-of-band,
    // e.g. the geo button appending a link). Puts the caret at the end.
    @ObservationIgnored var editorReload: (@MainActor () -> Void)?
    func registerEditorReload(_ reload: @MainActor @escaping () -> Void) { editorReload = reload }

    // Resign the editor's first responder — used by the keyboard bar's Done button (removing
    // the SwiftUI view alone doesn't reliably dismiss the UIKit keyboard).
    @ObservationIgnored var editorResign: (@MainActor () -> Void)?
    func registerEditorResign(_ resign: @MainActor @escaping () -> Void) { editorResign = resign }

    // Apply a highlight colour name ("" = clear) to the editor's current selection.
    @ObservationIgnored var editorHighlight: (@MainActor (String) -> Void)?
    func registerEditorHighlight(_ f: @MainActor @escaping (String) -> Void) { editorHighlight = f }

    // Delete the open `/query` at the caret before a slash command runs.
    @ObservationIgnored var editorDeleteSlash: (@MainActor () -> Void)?
    func registerEditorDeleteSlash(_ f: @MainActor @escaping () -> Void) { editorDeleteSlash = f }

    // Insert plain text at the caret (slash commands like /time, /today).
    @ObservationIgnored var editorInsertText: (@MainActor (String) -> Void)?
    func registerEditorInsertText(_ f: @MainActor @escaping (String) -> Void) { editorInsertText = f }

    // Toggle an inline format ("b"/"i"/"s"/"c") on the editor's selection.
    @ObservationIgnored var editorInline: (@MainActor (String) -> Void)?
    func registerEditorInline(_ f: @MainActor @escaping (String) -> Void) { editorInline = f }

    // Apply a text colour name ("" = clear) to the editor's selection.
    @ObservationIgnored var editorTextColor: (@MainActor (String) -> Void)?
    func registerEditorTextColor(_ f: @MainActor @escaping (String) -> Void) { editorTextColor = f }

    // Wrap the editor's selection in a link to the given URL/page hash.
    @ObservationIgnored var editorLink: (@MainActor (String) -> Void)?
    func registerEditorLink(_ f: @MainActor @escaping (String) -> Void) { editorLink = f }

    /// The editor produced a new source string for the current row → buffer + debounce-sync.
    func onEditorText(_ source: String) {
        if let stamped = stampedLogSource(source) {
            editText = stamped
            flushCurrent()      // commit at once — the stamp must not depend on the debounce
            editorReload?()     // re-render with the stamp, caret behind it
            return
        }
        editText = source
        scheduleFlush()
    }

    /// A blank bullet under a `#Log` parent gets its `HH:mm` the moment REAL content lands in it,
    /// not when it was created. Bullets born from the Return key are stamped on insert (see
    /// `logStamp`), but the ones the daily template seeds copy the template's empty text — and the
    /// day itself is created the first time the app opens, which may be hours before anything is
    /// written into it. Returns the stamped source, or nil when nothing should change.
    private func stampedLogSource(_ source: String) -> String? {
        guard logTimestamp, let id = editingID, let parent = parentMap[id], isLogBullet(parent) else { return nil }
        // only while the row is still blank in the doc — this is its first content
        guard RichText.plain(doc?.nodes[id]?.text ?? "", doc: doc)
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        // a revealed block marker ("# ", "> ") stays in front: the stamp belongs to the text
        var prefix = "", body = source
        if let sp = source.firstIndex(of: " "), sp != source.startIndex,
           Self.markFormats[String(source[..<sp])] != nil {
            prefix = String(source[...sp]); body = String(source[source.index(after: sp)...])
        }
        let plain = RichText.plain(body, doc: doc)
        guard !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              plain.range(of: #"^\d{2}:\d{2}\s"#, options: .regularExpression) == nil else { return nil }
        return prefix + Self.escapeHTML(logStamp(for: parent)) + body
    }

    private func scheduleFlush() {
        flushTask?.cancel()
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self, !Task.isCancelled else { return }
            self.flushCurrent()
        }
    }

    /// Commit the buffer into the doc + send it, if it changed.
    // Block-format markers revealed while editing (view-only — never stored), matching the web:
    // focusing a h1/h2/h3/quote line shows "# / ## / ### / > "; the format follows the marker
    // once editing leaves the line, and a deleted marker demotes to a plain bullet.
    private static let blockMarks: [String: String] = ["h1": "# ", "h2": "## ", "h3": "### ", "quote": "> "]
    private static let markFormats: [String: String] = ["#": "h1", "##": "h2", "###": "h3", ">": "quote"]
    private var revealedBlockMark = false

    /// A leading block marker split off the edit source, else (nil, unchanged).
    private func splitBlockMark(_ s: String) -> (fmt: String?, rest: String) {
        guard let sp = s.firstIndex(of: " "), sp != s.startIndex else { return (nil, s) }
        guard let fmt = Self.markFormats[String(s[..<sp])] else { return (nil, s) }
        return (fmt, String(s[s.index(after: sp)...]))
    }

    /// The format follows the marker when editing leaves the line. Runs BEFORE flushCurrent.
    private func finalizeBlockMark() {
        defer { revealedBlockMark = false }
        guard let id = editingID, let node = doc?.nodes[id] else { return }
        let want = splitBlockMark(editText).fmt
        if let want, want != node.format {
            doc?.nodes[id]?.format = want
            send([Op(kind: "update", node: id, hlc: clock.stamp(), patch: ["format": .string(want)])])
        } else if want == nil, revealedBlockMark, let cur = node.format, Self.blockMarks[cur] != nil {
            // the user deleted the revealed marker → back to a plain bullet
            doc?.nodes[id]?.format = nil
            send([Op(kind: "update", node: id, hlc: clock.stamp(), unset: ["format"])])
        }
    }

    func flushCurrent() {
        flushTask?.cancel()
        guard let id = editingID else { return }
        let stored = splitBlockMark(editText).rest   // the marker is view-only, never stored
        guard stored != (doc?.nodes[id]?.text ?? "") else { return }
        doc?.nodes[id]?.text = stored
        send([Op(kind: "update", node: id, hlc: clock.stamp(), patch: ["text": .string(stored)])])
    }

    func beginEdit(_ id: String) {
        if !selectedIDs.isEmpty { selectedIDs = [] }   // editing ends selection mode
        if editingID != id { finalizeBlockMark(); flushCurrent() }
        editingID = id
        var text = doc?.nodes[id]?.text ?? ""
        revealedBlockMark = false
        if let fmt = doc?.nodes[id]?.format, let mark = Self.blockMarks[fmt] {
            if !text.hasPrefix(mark) { text = mark + text }
            revealedBlockMark = true
        }
        editText = text
        clearLinkSuggestions()
        locationProvider.start()   // warm up location so the geo button is ready/instant
    }

    /// Return pressed in the rich editor: save this bullet, open a fresh sibling and make it the
    /// editing row — its editor auto-focuses. The old editor's end-editing is ignored because
    /// `editingID` has already moved on (see the guard in the editor delegate).
    func returnFromEditor() {
        guard let id = editingID else { return }
        finalizeBlockMark()
        flushCurrent()
        // Return on an EMPTY to-do (or numbered item) leaves the list instead of adding another
        // blank checkbox: the line drops back to a plain bullet and keeps the cursor. That's the
        // way out of the list that inheriting the format below otherwise wouldn't have — the
        // ⋯ menu's to-do toggle stays the explicit alternative.
        if let fmt = doc?.nodes[id]?.format, Self.listFormats.contains(fmt),
           (doc?.nodes[id]?.text ?? "").isEmpty, (doc?.nodes[id]?.children ?? []).isEmpty {
            setFormat(id, nil)
            editorReload?()
            return
        }
        guard let new = insertSibling(after: id) else { editingID = nil; return }
        editingID = new
        // start from the node's own text, not "" — a new bullet under #Log is created WITH its
        // HH:mm stamp, and blanking the buffer here would wipe it on the next flush
        editText = doc?.nodes[new]?.text ?? ""
        clearLinkSuggestions()
    }

    /// Backspace at the very start of an EMPTY leaf bullet → delete it and move editing to the
    /// bullet visually above (previous sibling's last descendant, else the parent). Returns the
    /// id now being edited, or nil if it shouldn't be handled (non-empty, has children, or it's
    /// the first bullet of a page/day with nothing above).
    @discardableResult
    func backspaceDelete(_ id: String) -> String? {
        guard let node = doc?.nodes[id], (node.text ?? "").isEmpty, (node.children ?? []).isEmpty else { return nil }
        guard let parent = parentMap[id], let sibs = doc?.nodes[parent]?.children,
              let idx = sibs.firstIndex(of: id) else { return nil }
        let target: String
        if idx > 0 {
            target = lastDescendant(of: sibs[idx - 1])
        } else if parent != doc?.root, doc?.nodes[parent]?.cal != "day" {
            target = parent                        // first child → fold up into the parent
        } else {
            return nil                             // first bullet of a page/day → nothing above
        }
        delete(id)
        editingID = target
        editText = doc?.nodes[target]?.text ?? ""
        clearLinkSuggestions()
        return target
    }

    /// The deepest last (visible) descendant of `id` — the node right above its next sibling.
    private func lastDescendant(of id: String) -> String {
        var cur = id
        while !(doc?.nodes[cur]?.collapsed ?? false), let last = doc?.nodes[cur]?.children?.last {
            cur = last
        }
        return cur
    }

    /// Dismiss the keyboard from the Done button. Resigning the text view triggers
    /// textViewDidEndEditing → blurred(), which commits and clears editingID. Fall back to
    /// dropping the row directly if no editor registered.
    func endEditing() {
        if let editorResign {
            editorResign()
        } else {
            finalizeBlockMark()
            flushCurrent()
            editingID = nil
            clearLinkSuggestions()
        }
    }

    /// The edited field lost focus (keyboard dismissed / tapped elsewhere).
    func blurred() {
        finalizeBlockMark()
        flushCurrent()
        editingID = nil
        clearLinkSuggestions()
        locationProvider.stop()
        if pendingRemoteRefresh {
            pendingRemoteRefresh = false
            Task { await loadDoc() }   // catch up on remote changes deferred during editing
        }
    }

    // MARK: - [[ page / (( block autocomplete (like the desktop's caret popup)

    func clearLinkSuggestions() {
        if !linkSuggestions.isEmpty { linkSuggestions = [] }
        linkSuggestKind = nil
        if !slashCommands.isEmpty { slashCommands = [] }
    }

    /// Recompute the autocomplete list from the plain text before the real caret (the editor
    /// passes it in). Looks for the last unclosed `[[` (pages) or `((` (blocks); the text after
    /// it is the live query.
    func updateSuggestions(before: String) {
        guard let id = editingID else { clearLinkSuggestions(); return }
        if let q = tailQuery(before, open: "[[", closeChar: "]") {
            clearSlashOnly()
            linkSuggestKind = .page
            linkSuggestions = pageSuggestions(q)
        } else if let q = tailQuery(before, open: "((", closeChar: ")") {
            clearSlashOnly()
            linkSuggestKind = .block
            linkSuggestions = blockSuggestions(q)
        } else if let tag = tagTail(before) {
            clearSlashOnly()
            let sugg = tagSuggestions(tag)
            if sugg.isEmpty { clearLinkSuggestions() }
            else { linkSuggestKind = .tag; linkSuggestions = sugg }
        } else if let q = slashTail(before) {
            if !linkSuggestions.isEmpty { linkSuggestions = []; linkSuggestKind = nil }
            slashCommands = matchingSlashCommands(id, query: q)
        } else {
            clearLinkSuggestions()
        }
    }

    private func clearSlashOnly() { if !slashCommands.isEmpty { slashCommands = [] } }

    /// The query after a `/` that starts a word (line start or after whitespace) with no space
    /// after it — the slash-menu trigger. Returns nil for e.g. `http://` or `and/or`.
    private func slashTail(_ text: String) -> String? {
        guard let r = text.range(of: "/", options: .backwards) else { return nil }
        if let prev = text[..<r.lowerBound].last, !prev.isWhitespace { return nil }
        let tail = text[r.upperBound...]
        if tail.contains(where: { $0.isWhitespace }) { return nil }
        return String(tail)
    }

    /// The full slash-command set for `id`, filtered by `query` (case-insensitive substring).
    private func matchingSlashCommands(_ id: String, query: String) -> [SlashCommand] {
        let q = query.lowercased()
        let fmt: (String, String, String, String?) -> SlashCommand = { key, label, icon, value in
            SlashCommand(id: key, label: label, icon: icon) { [weak self] in self?.setFormat(id, value) }
        }
        let all: [SlashCommand] = [
            fmt("h1", "Heading 1", "textformat.size.larger", "h1"),
            fmt("h2", "Heading 2", "textformat.size", "h2"),
            fmt("h3", "Heading 3", "textformat.size.smaller", "h3"),
            fmt("todo", "To-do", "checkmark.square", "todo"),
            fmt("number", "Numbered list", "list.number", "number"),
            fmt("quote", "Quote", "text.quote", "quote"),
            fmt("code", "Code block", "curlybraces", "codeblock"),
            fmt("divider", "Divider", "minus", "divider"),
            SlashCommand(id: "time", label: "Time", icon: "clock") { [weak self] in self?.insertCurrentTime() },
            SlashCommand(id: "today", label: "Today", icon: "calendar") { [weak self] in self?.insertTodayLink() },
            SlashCommand(id: "done", label: "Complete", icon: "checkmark.circle") { [weak self] in self?.toggleDone(id) },
            SlashCommand(id: "duplicate", label: "Duplicate", icon: "plus.square.on.square") { [weak self] in self?.duplicate(id) },
            SlashCommand(id: "select", label: "Select", icon: "checklist") { [weak self] in self?.startSelection(id) },
            SlashCommand(id: "copylink", label: "Copy link", icon: "link") { [weak self] in self?.copyNodeLink(id) },
            SlashCommand(id: "delete", label: "Delete", icon: "trash") { [weak self] in self?.delete(id) },
        ] + templates().map { t in
            SlashCommand(id: "template-" + t.id, label: "Template: " + t.label, icon: "doc.on.doc") { [weak self] in
                self?.startTemplate(t.id, at: id)
            }
        }
        return q.isEmpty ? all : all.filter { $0.label.lowercased().contains(q) || $0.id.contains(q) }
    }

    /// A slash command was chosen → delete the typed `/query`, then run it.
    func runSlashCommand(_ cmd: SlashCommand) {
        editorDeleteSlash?()
        cmd.run()
        clearLinkSuggestions()
    }

    /// `/time` → insert the current `HH:mm` plus a trailing space at the caret (e.g. "21:23 ").
    private func insertCurrentTime() {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        editorInsertText?(f.string(from: Date()) + " ")
    }

    /// `/today` → insert a `[[…]]` wikilink to today's journal day. Ensures the day exists first so
    /// the link resolves to it on blur instead of spawning a duplicate top-level page.
    private func insertTodayLink() {
        ensureToday()
        editorInsertText?("[[\(Journal.label(for: Date()))]] ")
    }

    /// The query after the last `open` marker, or nil if that marker is already closed
    /// (its close bracket appears after it) or spans a newline.
    private func tailQuery(_ text: String, open: String, closeChar: Character) -> String? {
        guard let r = text.range(of: open, options: .backwards) else { return nil }
        let tail = text[r.upperBound...]
        if tail.contains(closeChar) || tail.contains("\n") { return nil }
        return String(tail)
    }

    private func pageSuggestions(_ query: String) -> [LinkSuggestion] {
        guard let doc else { return [] }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        var out: [LinkSuggestion] = []
        // top-level pages (skip the calendar root)
        for id in doc.nodes[doc.root]?.children ?? [] where doc.nodes[id]?.cal == nil {
            let title = RichText.plain(doc.nodes[id]?.text ?? "", doc: doc).trimmingCharacters(in: .whitespaces)
            guard !title.isEmpty else { continue }
            if q.isEmpty || title.lowercased().contains(q) { out.append(LinkSuggestion(id: id, title: title, isCreate: false)) }
        }
        // journal day pages, like the desktop's page picker (only when narrowing)
        if !q.isEmpty {
            for (id, node) in doc.nodes where node.cal == "day" {
                let title = (node.text ?? "").trimmingCharacters(in: .whitespaces)
                if title.lowercased().contains(q) { out.append(LinkSuggestion(id: id, title: title, isCreate: false)) }
            }
        }
        var result = Array(out.prefix(8))
        // attach each page's linked-reference count (one pass over the doc for all of them)
        let counts = pageReferenceCounts(Set(result.map(\.id)))
        result = result.map { LinkSuggestion(id: $0.id, title: $0.title, isCreate: false, count: counts[$0.id] ?? 0) }
        if !q.isEmpty, !out.contains(where: { $0.title.lowercased() == q }) {
            result.append(LinkSuggestion(id: "__create__", title: query.trimmingCharacters(in: .whitespaces), isCreate: true))
        }
        return result
    }

    /// The `#`/`@` tag token being typed at the caret (incl. the sigil), or nil. Fires only when the
    /// sigil starts a word (line start or after whitespace/`(`) with no whitespace after it.
    private func tagTail(_ text: String) -> String? {
        guard let idx = text.lastIndex(where: { $0 == "#" || $0 == "@" }) else { return nil }
        if let prev = text[..<idx].last, !(prev.isWhitespace || prev == "(") { return nil }
        let tail = text[idx...]
        if tail.dropFirst().contains(where: { $0.isWhitespace }) { return nil }
        return String(tail)
    }

    /// Existing tags matching the typed `#`/`@` prefix, most-used first, with their usage counts.
    private func tagSuggestions(_ token: String) -> [LinkSuggestion] {
        let q = token.lowercased()
        let counts = allTagCounts()
        return counts.keys
            .filter { $0.lowercased().hasPrefix(q) && $0.lowercased() != q }
            .sorted { (counts[$0] ?? 0, $1) > (counts[$1] ?? 0, $0) }
            .prefix(8)
            .map { LinkSuggestion(id: $0, title: $0, isCreate: false, count: counts[$0] ?? 0) }
    }

    private var tagCountCache: [String: Int]?
    private var tagCountCacheAt = Date.distantPast

    /// tag → how many times it's used across the doc (cached briefly; recomputed while typing).
    private func allTagCounts() -> [String: Int] {
        if let c = tagCountCache, Date().timeIntervalSince(tagCountCacheAt) < 5 { return c }
        guard let doc else { return [:] }
        var counts: [String: Int] = [:]
        let re = try? NSRegularExpression(pattern: "(?:^|[\\s(])([#@][\\p{L}\\p{N}_][\\p{L}\\p{N}_\\-/]*)")
        for node in doc.nodes.values {
            let text = RichText.plain(node.text ?? "", doc: doc)   // strip HTML so hrefs aren't seen as tags
            guard text.contains("#") || text.contains("@") else { continue }
            let ns = text as NSString
            re?.enumerateMatches(in: text, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
                guard let m, let r = Range(m.range(at: 1), in: text) else { return }
                counts[String(text[r]), default: 0] += 1
            }
        }
        tagCountCache = counts; tagCountCacheAt = Date()
        return counts
    }

    /// For each page id, how many blocks link it (`#/n/id`) — one pass over the doc, deduped per block.
    private func pageReferenceCounts(_ ids: Set<String>) -> [String: Int] {
        guard let doc, !ids.isEmpty else { return [:] }
        var counts: [String: Int] = [:]
        let re = try? NSRegularExpression(pattern: "#/n/([A-Za-z0-9_-]+)")
        for node in doc.nodes.values {
            guard let text = node.text, text.contains("#/n/") else { continue }
            let ns = text as NSString
            var seen = Set<String>()
            re?.enumerateMatches(in: text, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
                guard let m, let r = Range(m.range(at: 1), in: text) else { return }
                let pid = String(text[r])
                if ids.contains(pid), !seen.contains(pid) { seen.insert(pid); counts[pid, default: 0] += 1 }
            }
        }
        return counts
    }

    private func blockSuggestions(_ query: String) -> [LinkSuggestion] {
        guard let doc else { return [] }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }   // a bare (( would match everything — wait for a query
        var out: [LinkSuggestion] = []
        for (id, node) in doc.nodes where id != editingID && node.cal == nil {
            let hay = plainCache[id] ?? RichText.plain(node.text ?? "", doc: doc).lowercased()
            guard hay.contains(q) else { continue }
            let title = RichText.plain(node.text ?? "", doc: doc).trimmingCharacters(in: .whitespaces)
            if !title.isEmpty { out.append(LinkSuggestion(id: id, title: title, isCreate: false)) }
        }
        return Array(out.prefix(8))
    }

    /// A keyboard-bar chip was tapped → let the active editor splice the token in at the real
    /// caret (it renders inline and serializes back to source).
    func acceptLinkSuggestion(_ s: LinkSuggestion) {
        editorInsert?(s)
    }

    /// The rendered display text + the verbatim source to store for a chosen suggestion:
    /// a real `<a href="#/n/…">` page link (creating the page if needed), or a live `((id))`
    /// block reference. Matches what the desktop stores.
    func tokenSource(for s: LinkSuggestion, kind: LinkKind) -> (display: String, source: String) {
        switch kind {
        case .page:
            let pageID = s.isCreate ? createPage(title: s.title) : s.id
            guard !pageID.isEmpty else { return ("", "") }
            return (s.title, "<a href=\"#/n/\(pageID)\" rel=\"noopener\">\(Self.escapeHTML(s.title))</a>")
        case .block:
            guard doc?.nodes[s.id] != nil else { return ("", "") }
            let display = RichText.plain(doc?.nodes[s.id]?.text ?? "", doc: doc).trimmingCharacters(in: .whitespaces)
            return (display.isEmpty ? "ref" : display, "((\(s.id)))")
        case .tag:
            return (s.title, s.title)   // a tag is plain text, e.g. "#project"
        }
    }

    /// Create a new top-level page with `title`; returns its id.
    /// Rename a page/bullet — replaces its text with a plain (escaped) title.
    func renamePage(_ id: String, to title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard doc?.nodes[id] != nil, !t.isEmpty else { return }
        let old = RichText.plain(doc?.nodes[id]?.text ?? "", doc: doc).trimmingCharacters(in: .whitespacesAndNewlines)
        let html = Self.escapeHTML(t)
        doc?.nodes[id]?.text = html
        if editingID == id { editText = html; editorReload?() }
        send([Op(kind: "update", node: id, hlc: clock.stamp(), patch: ["text": .string(html)])])
        relabelPageLinks(id, from: old, to: t)
    }

    /// A rename follows through to every link that still carries the old title as its label
    /// (web parity: `relabelPageLinks`). Labels someone typed by hand are left alone — only the
    /// ones that were showing the title get updated.
    private func relabelPageLinks(_ pageID: String, from old: String, to new: String) {
        guard !old.isEmpty, !new.isEmpty, old != new, let doc else { return }
        let esc = NSRegularExpression.escapedPattern(for: pageID)
        guard let re = try? NSRegularExpression(pattern: "(<a href=\"#/n/\(esc)\"[^>]*>)([^<]*)(</a>)") else { return }
        for (nid, node) in doc.nodes {
            guard nid != pageID, let text = node.text, text.contains("#/n/\(pageID)\"") else { continue }
            var result = text as NSString
            var changed = false
            for m in re.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).reversed() {
                let label = result.substring(with: m.range(at: 2))
                guard RichText.plain(label, doc: doc).trimmingCharacters(in: .whitespaces) == old else { continue }
                let repl = result.substring(with: m.range(at: 1)) + Self.escapeHTML(new) + result.substring(with: m.range(at: 3))
                result = result.replacingCharacters(in: m.range, with: repl) as NSString
                changed = true
            }
            guard changed else { continue }
            let updated = result as String
            self.doc?.nodes[nid]?.text = updated
            if editingID == nid { editText = updated; editorReload?() }
            send([Op(kind: "update", node: nid, hlc: clock.stamp(), patch: ["text": .string(updated)])])
        }
    }

    /// Persist a specific node's text — used on blur/transition so a bullet's resolved links get
    /// saved even when focus has already moved to another row (editText tracks only the active row).
    func persistText(_ id: String, _ raw: String) {
        // the revealed block marker is view-only — never store it (this path runs from the
        // editor's didEndEditing and would otherwise bypass flushCurrent's stripping)
        let text = splitBlockMark(raw).rest
        guard doc?.nodes[id] != nil, text != (doc?.nodes[id]?.text ?? "") else { return }
        doc?.nodes[id]?.text = text
        if editingID == id { editText = raw }
        send([Op(kind: "update", node: id, hlc: clock.stamp(), patch: ["text": .string(text)])])
    }

    /// On blur, turn the editor's raw markdown back into stored HTML: `[[Name]]` → an internal
    /// `<a href="#/n/ID">` (resolving/creating the page), `[text](url)` → an external `<a href>`,
    /// and inline `**bold**` / `*italic*` / `` `code` `` / `~~strike~~` → `<b>`/`<i>`/`<code>`/`<s>`.
    /// `((id))` is already the stored form. Mirrors the web editorInputHook, but at blur time.
    /// `linkIDs` (label → page id, collected when the row was rendered) re-attaches a `[[Label]]`
    /// to the page it actually came from. Resolving purely by name breaks the moment a page is
    /// renamed: the old label finds nothing, `pageIdForName` creates a fresh page, and the link
    /// silently moves to that empty duplicate — taking its map and its Location:: with it.
    func resolveEditorMarkdown(_ html: String, linkIDs: [String: String] = [:]) -> String {
        var out = html
        // [text](url) → external link
        if let re = try? NSRegularExpression(pattern: #"\[([^\[\]\n]+)\]\((https?://[^\s()]+|www\.[^\s()]+|mailto:[^\s()]+)\)"#) {
            let ns = out as NSString
            var result = ""; var last = 0
            for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
                result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                let text = ns.substring(with: m.range(at: 1))
                var url = ns.substring(with: m.range(at: 2))
                if url.lowercased().hasPrefix("www.") { url = "https://" + url }
                result += "<a href=\"\(Self.escapeHTMLAttr(url))\" rel=\"noopener\">\(text)</a>"
                last = m.range.location + m.range.length
            }
            result += ns.substring(from: last); out = result
        }
        // [[Name]] → internal link (find or create the page)
        if let re = try? NSRegularExpression(pattern: #"\[\[([^\[\]\n]+)\]\]"#) {
            let ns = out as NSString
            var result = ""; var last = 0
            for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
                result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                let name = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
                // the link this label came from wins over a by-name lookup — an untouched label
                // must keep pointing at its page even after the page was renamed
                let known = linkIDs[name].flatMap { doc?.nodes[$0] != nil ? $0 : nil }
                let id = known ?? pageIdForName(name)
                result += id.isEmpty ? "[[\(name)]]" : "<a href=\"#/n/\(id)\" rel=\"noopener\">\(name)</a>"
                last = m.range.location + m.range.length
            }
            result += ns.substring(from: last); out = result
        }
        // bare SOTA summit references (LA/FM-178) autolink to their sotl.as page — web parity.
        // Skipped inside existing links/code (next closing tag would be </a>/</code>) and inside
        // URLs/attributes (preceded by / " = or a word character).
        if let re = try? NSRegularExpression(pattern: #"(?<![\w/"=-])([A-Z0-9]{1,3}/[A-Z]{2}-\d{3})(?![\w-])(?![^<]*</(?:a|code)>)"#) {
            let ns = out as NSString
            var result = ""; var last = 0
            for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
                result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                let ref = ns.substring(with: m.range(at: 1))
                result += "<a href=\"https://sotl.as/summits/\(ref)\" rel=\"noopener\">\(ref)</a>"
                last = m.range.location + m.range.length
            }
            result += ns.substring(from: last); out = result
        }
        // inline formatting → HTML tags. Order matters: code first (backticks protect their
        // content), then bold before italic so `**` isn't consumed by the single-`*` rule.
        func replace(_ pattern: String, _ template: String) {
            guard let re = try? NSRegularExpression(pattern: pattern) else { return }
            out = re.stringByReplacingMatches(in: out, range: NSRange(location: 0, length: (out as NSString).length), withTemplate: template)
        }
        replace(#"`([^`\n]+?)`"#, "<code>$1</code>")
        replace(#"\*\*([^\n]+?)\*\*"#, "<b>$1</b>")
        replace(#"__([^\n]+?)__"#, "<u>$1</u>")
        replace(#"~~([^\n]+?)~~"#, "<s>$1</s>")
        replace(#"(?<!\*)\*([^*\n]+?)\*(?!\*)"#, "<i>$1</i>")
        return out
    }

    /// The id of the page whose title matches `name` (top-level page or daily note), creating a
    /// top-level page only if no existing page/day matches — so journal links resolve to their day
    /// instead of spawning a duplicate page.
    private func pageIdForName(_ name: String) -> String {
        let q = name.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return "" }
        if let existing = RichText.pageID(named: q, doc: doc) { return existing }
        return createPage(title: q)
    }

    private func createPage(title: String, geo: String? = nil) -> String {
        guard let root = doc?.root else { return "" }
        let id = clock.newID()
        doc?.nodes[id] = RNode(text: title, children: [], geo: geo)
        if doc?.nodes[root]?.children == nil { doc?.nodes[root]?.children = [] }
        let ord = doc?.nodes[root]?.children?.count ?? 0
        doc?.nodes[root]?.children?.append(id)
        parentMap[id] = root
        var data: [String: JSONValue] = ["text": .string(title)]
        if let geo { data["geo"] = .string(geo) }
        send([Op(kind: "insert", node: id, hlc: clock.stamp(), parent: root, ord: ord, data: data)])
        return id
    }

    /// Existing top-level page whose title matches `title`, else a freshly created one. When a
    /// `geo` flag is asked for (e.g. "raw"), it is stamped on the page — created or reused — so
    /// the choice not to reverse-geocode is durable and every client (web included) honours it.
    private func findOrCreatePage(title: String, geo: String? = nil) -> String {
        if let doc, let existing = (doc.nodes[doc.root]?.children ?? []).first(where: {
            doc.nodes[$0]?.cal == nil &&
            RichText.plain(doc.nodes[$0]?.text ?? "", doc: doc).trimmingCharacters(in: .whitespaces) == title
        }) {
            // Reconcile the flag to the caller's intent — a warm fix reuses the same coordinate
            // page back-to-back, so a "resolve" tap must CLEAR a prior "raw" flag (else the
            // geocode guard blocks it), and a "raw" tap must set it. Latest intent wins.
            if self.doc?.nodes[existing]?.geo != geo {
                self.doc?.nodes[existing]?.geo = geo
                if let geo {
                    send([Op(kind: "update", node: existing, hlc: clock.stamp(), patch: ["geo": .string(geo)])])
                } else {
                    send([Op(kind: "update", node: existing, hlc: clock.stamp(), unset: ["geo"])])
                }
            }
            return existing
        }
        return createPage(title: title, geo: geo)
    }

    /// Tapping a #tag/@mention → navigate to the page with that title, creating it if none exists
    /// (mirrors the web's openTag → getOrCreatePage → zoomTo). Uses a case-insensitive title match
    /// and, unlike findOrCreatePage, never touches a page's geo flag.
    @discardableResult
    func openTag(_ name: String) -> String? {
        let title = name.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        if let existing = RichText.pageID(named: title, doc: doc) { return existing }
        return createPage(title: title)
    }

    /// Geo button: fetch the current position and append it as a `[[coords]]` page link to the
    /// bullet you started from (find-or-create the coordinates page). Appending — rather than a
    /// caret splice — means it works whether or not the editor kept focus during the fetch.
    /// - Parameter resolveAddress: reverse-geocode the tag to a street address (the default,
    ///   from `geoResolveAddress`), or keep it as a raw `lat, lon` page. A raw page is stamped
    ///   `geo:"raw"` so no client later geocodes it behind your back.
    func insertGeoLink(resolveAddress: Bool) async {
        guard !locating, let id = editingID else { return }
        locationProvider.start()
        // use the warm fix if we have one; otherwise poll briefly (bounded — never hangs)
        if locationProvider.current == nil {
            locating = true
            defer { locating = false }
            for _ in 0..<30 where locationProvider.current == nil {
                try? await Task.sleep(nanoseconds: 300_000_000)   // ~9s max
            }
        }
        guard let coord = locationProvider.current else {
            geoMessage = "Standort nicht verfügbar — kurz warten, dann erneut versuchen"
            return
        }
        let title = String(format: "%.5f, %.5f", coord.latitude, coord.longitude)
        // Stand in the same spot twice and the fix differs by a few metres, so the coordinate
        // title never matches and a second page appears for one place. Reuse the place you
        // already have when the new fix is within GEO_SAME_PLACE_M of its stored coordinates —
        // no new page, no second geocoder query, and the link carries the name you gave it.
        // Only for the address flow: "coordinates only" means this exact point, every time.
        if resolveAddress, let near = nearbyLocationPage(coord.latitude, coord.longitude) {
            let label = RichText.plain(doc?.nodes[near]?.text ?? "", doc: doc).trimmingCharacters(in: .whitespaces)
            appendGeo(to: id, source: "<a href=\"#/n/\(near)\" rel=\"noopener\">\(Self.escapeHTML(label))</a>")
            return
        }
        let pageID = findOrCreatePage(title: title, geo: resolveAddress ? nil : "raw")
        guard !pageID.isEmpty else { return }
        appendGeo(to: id, source: "<a href=\"#/n/\(pageID)\" rel=\"noopener\">\(Self.escapeHTML(title))</a>")
        if resolveAddress {
            await geocodeAndRetitle(pageID, lat: coord.latitude, lon: coord.longitude)   // resolve the address + retitle
        }
    }

    /// Append a source fragment to a bullet (separated by a space) and sync. If that bullet is
    /// being edited, base off the live buffer (not the possibly-stale doc) and re-render the
    /// editor so the link shows immediately without dropping unsynced typing.
    private func appendGeo(to id: String, source: String) {
        let editing = (editingID == id)
        let base = editing ? editText : (doc?.nodes[id]?.text ?? "")
        let next = base + (base.isEmpty || base.hasSuffix(" ") ? "" : " ") + source
        doc?.nodes[id]?.text = next
        if editing { editText = next; editorReload?() }
        send([Op(kind: "update", node: id, hlc: clock.stamp(), patch: ["text": .string(next)])])
    }

    /// Append a dictated transcript (plain text) to a bullet, HTML-escaped so it can't inject
    /// markup, reusing the same live-buffer-aware append path as the geo link.
    func insertTranscript(_ text: String, to id: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, doc?.nodes[id] != nil else { return }
        appendGeo(to: id, source: Self.escapeHTML(trimmed))
    }

    private static func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func escapeHTMLAttr(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: - Geo (reverse geocoding + coordinates, mirroring the web app)

    private static let coordRE = try? NSRegularExpression(pattern: #"(-?\d{1,3}\.\d+)\s*,\s*(-?\d{1,3}\.\d+)"#)

    /// Parse "lat, lon" out of text (tags stripped), validating ranges.
    func parseCoords(_ text: String) -> (lat: Double, lon: Double)? {
        let s = RichText.plain(text, doc: doc)
        let ns = s as NSString
        guard let m = Self.coordRE?.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges >= 3,
              let lat = Double(ns.substring(with: m.range(at: 1))), let lon = Double(ns.substring(with: m.range(at: 2))),
              abs(lat) <= 90, abs(lon) <= 180 else { return nil }
        return (lat, lon)
    }

    /// A location page's coordinate — a "Coordinates:: lat, lon" attribute child wins
    /// (roam-atlas convention, what the web writes now), then the legacy bare-coords
    /// first bullet, then the title itself.
    /// How far two fixes may sit apart and still count as the same place. GPS drifts by a few
    /// metres indoors and near buildings; 25 m absorbs that without swallowing the next address
    /// down the street.
    static let samePlaceMetres = 25.0

    /// Metres between two coordinates (haversine — the earth's curvature is irrelevant at this
    /// scale, but it costs nothing and stays correct away from the equator).
    static func metresBetween(_ a: (lat: Double, lon: Double), _ b: (lat: Double, lon: Double)) -> Double {
        let r = 6_371_000.0
        let p1 = a.lat * .pi / 180, p2 = b.lat * .pi / 180
        let dp = p2 - p1, dl = (b.lon - a.lon) * .pi / 180
        let h = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return 2 * r * asin(min(1, sqrt(h)))
    }

    /// An existing location page whose stored coordinates are within `samePlaceMetres` of the
    /// given fix — the nearest one, if several qualify.
    func nearbyLocationPage(_ lat: Double, _ lon: Double) -> String? {
        guard let doc else { return nil }
        var best: (id: String, d: Double)?
        for id in doc.nodes[doc.root]?.children ?? [] where doc.nodes[id]?.cal == nil {
            guard doc.nodes[id]?.geo != "raw", let c = pageCoords(id) else { continue }
            let d = Self.metresBetween((lat, lon), c)
            guard d <= Self.samePlaceMetres else { continue }
            if best == nil || d < best!.d { best = (id, d) }
        }
        return best?.id
    }

    func pageCoords(_ id: String) -> (lat: Double, lon: Double)? {
        guard let n = doc?.nodes[id] else { return nil }
        for c in n.children ?? [] {
            let plain = RichText.plain(doc?.nodes[c]?.text ?? "", doc: doc).trimmingCharacters(in: .whitespaces)
            let lower = plain.lowercased()
            if lower.hasPrefix("coordinates::"), let coord = parseCoords(String(plain.dropFirst(13))) {
                return coord
            }
            // Location:: is polymorphic — a value that IS a bare coordinate pair counts directly
            // (anchored match, so an address merely containing numbers doesn't false-positive)
            if lower.hasPrefix("location::") {
                let v = String(plain.dropFirst(10)).trimmingCharacters(in: .whitespaces)
                if v.range(of: #"^-?\d{1,3}\.\d+\s*,\s*-?\d{1,3}\.\d+$"#, options: .regularExpression) != nil,
                   let coord = parseCoords(v) {
                    return coord
                }
            }
        }
        // legacy fallbacks are anchored: a first bullet / title that IS a bare coordinate pair
        func bare(_ text: String) -> (lat: Double, lon: Double)? {
            let plain = RichText.plain(text, doc: doc).trimmingCharacters(in: .whitespaces)
            guard plain.range(of: #"^-?\d{1,3}\.\d+\s*,\s*-?\d{1,3}\.\d+$"#, options: .regularExpression) != nil else { return nil }
            return parseCoords(plain)
        }
        if let first = n.children?.first, let c = bare(doc?.nodes[first]?.text ?? "") { return c }
        return bare(n.text ?? "")
    }

    /// The first SOTA summit reference a bullet's text links to (sotl.as link), else nil.
    static func sotaRef(in text: String) -> String? {
        guard text.contains("sotl.as/summits/") else { return nil }
        let ns = text as NSString
        guard let re = try? NSRegularExpression(pattern: #"https://sotl\.as/summits/([A-Z0-9]{1,3}/[A-Z]{2}-\d{3})"#),
              let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    /// The coordinate of the first location page a bullet's text links to, else nil.
    func linkedCoords(in text: String) -> (lat: Double, lon: Double)? {
        guard text.contains("#/n/") else { return nil }
        let ns = text as NSString
        guard let re = try? NSRegularExpression(pattern: "href=\"#/n/([A-Za-z0-9_-]+)\"") else { return nil }
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            if let c = pageCoords(ns.substring(with: m.range(at: 1))) { return c }
        }
        return nil
    }

    /// Reverse-geocode a fresh coordinate page: keep the raw coords in its first bullet, retitle the
    /// page to the address, and relabel links whose text is still the raw coords (mirrors the web).
    func geocodeAndRetitle(_ pageID: String, lat: Double, lon: Double) async {
        guard let api, doc?.nodes[pageID] != nil else { return }
        if doc?.nodes[pageID]?.geo == "raw" { return }   // user chose coordinates only — never retitle
        let address = (try? await api.reverseGeocode(lat: lat, lon: lon)) ?? ""
        guard !address.isEmpty, parseCoords(doc?.nodes[pageID]?.text ?? "") != nil else { return }
        // written as the unified Location:: attribute (what the web writes and reads first)
        let coordsText = String(format: "Location:: %.5f, %.5f", lat, lon)
        let first = doc?.nodes[pageID]?.children?.first
        if first.flatMap({ parseCoords(doc?.nodes[$0]?.text ?? "") }) == nil {
            let newID = clock.newID()
            doc?.nodes[newID] = RNode(text: Self.escapeHTML(coordsText), children: [])
            if doc?.nodes[pageID]?.children == nil { doc?.nodes[pageID]?.children = [] }
            doc?.nodes[pageID]?.children?.insert(newID, at: 0)
            parentMap[newID] = pageID
            send([Op(kind: "insert", node: newID, hlc: clock.stamp(), parent: pageID, ord: 0, data: ["text": .string(Self.escapeHTML(coordsText))])])
        }
        // A second capture at the same place gets a FRESH coordinate title (GPS jitter), so
        // find-or-create can't match it — yet both geocode to the same address. Renaming would
        // leave two pages with that title, and the next link resolved by name picks whichever
        // comes first. Fold into the existing page instead (web parity: mergeLocationPage).
        if let existing = RichText.pageID(named: address, doc: doc), existing != pageID {
            mergeLocationPage(pageID, into: existing, address: address)
            return
        }
        let addr = Self.escapeHTML(address)
        doc?.nodes[pageID]?.text = addr
        send([Op(kind: "update", node: pageID, hlc: clock.stamp(), patch: ["text": .string(addr)])])
        // relabel every link whose visible label is still the raw coordinates → the address
        for nid in (doc?.nodes.keys).map(Array.init) ?? [] {
            guard let t = doc?.nodes[nid]?.text, t.contains("#/n/\(pageID)\"") else { continue }
            let relabeled = relabelCoordLinks(t, pageID: pageID, label: addr)
            if relabeled != t {
                doc?.nodes[nid]?.text = relabeled
                if editingID == nid { editText = relabeled; editorReload?() }
                send([Op(kind: "update", node: nid, hlc: clock.stamp(), patch: ["text": .string(relabeled)])])
            }
        }
    }

    /// Fold a freshly geocoded coordinate page into the page that already carries that address:
    /// its bullets move over, every link is re-pointed (and a raw-coordinate label becomes the
    /// address), then the duplicate goes. The fresh fix is dropped — the target keeps its own
    /// coordinates, exactly as the web does.
    private func mergeLocationPage(_ pageID: String, into target: String, address: String) {
        guard doc?.nodes[target] != nil else { return }
        for kid in doc?.nodes[pageID]?.children ?? [] {
            move(kid, to: target, ord: doc?.nodes[target]?.children?.count ?? 0)
        }
        let addr = Self.escapeHTML(address)
        let needle = "#/n/\(pageID)\""
        for nid in (doc?.nodes.keys).map(Array.init) ?? [] {
            guard let t = doc?.nodes[nid]?.text, t.contains(needle) else { continue }
            let moved = t.replacingOccurrences(of: needle, with: "#/n/\(target)\"")
            let next = relabelCoordLinks(moved, pageID: target, label: addr)
            doc?.nodes[nid]?.text = next
            if editingID == nid { editText = next; editorReload?() }
            send([Op(kind: "update", node: nid, hlc: clock.stamp(), patch: ["text": .string(next)])])
        }
        delete(pageID)
    }

    private func relabelCoordLinks(_ html: String, pageID: String, label: String) -> String {
        let esc = NSRegularExpression.escapedPattern(for: pageID)
        guard let re = try? NSRegularExpression(pattern: "(<a href=\"#/n/\(esc)\"[^>]*>)([^<]*)(</a>)") else { return html }
        var result = html as NSString
        for m in re.matches(in: html, range: NSRange(location: 0, length: (html as NSString).length)).reversed() {
            if parseCoords(result.substring(with: m.range(at: 2))) != nil {
                let repl = result.substring(with: m.range(at: 1)) + label + result.substring(with: m.range(at: 3))
                result = result.replacingCharacters(in: m.range, with: repl) as NSString
            }
        }
        return result as String
    }

    private var plainCache: [String: String] = [:]

    func reindex() {
        var map: [String: String] = [:]
        var plain: [String: String] = [:]
        for (id, node) in doc?.nodes ?? [:] {
            for child in node.children ?? [] { map[child] = id }
            plain[id] = RichText.plain(node.text ?? "", doc: doc).lowercased()
        }
        parentMap = map
        plainCache = plain
        dayCache = nil          // the doc was (re)loaded wholesale → re-derive the days
        invalidateRefIndex()
    }

    func parentOf(_ id: String) -> String? { parentMap[id] }

    // MARK: - Journal days (cached)

    /// Derived days, plus the node count they were derived from — see `journalDays`.
    @ObservationIgnored private var dayCache: (nodeCount: Int, days: [JournalDay])?

    /// The journal's days, newest first. `JournalView.body` re-runs on every `doc` mutation —
    /// i.e. after every debounced keystroke flush — and re-deriving this means a full pass over
    /// `doc.nodes` plus a sort, so the result is cached.
    ///
    /// The cache key is the node count: editing a bullet's text (the hot path) leaves it alone,
    /// while creating or deleting any node — which is the only way a day node can appear or
    /// disappear — changes it and forces a recompute.
    var journalDays: [JournalDay] {
        guard let doc else { return [] }
        if let c = dayCache, c.nodeCount == doc.nodes.count { return c.days }
        let days = Journal.days(doc)
        dayCache = (doc.nodes.count, days)
        return days
    }

    /// Whether `id` is a real page — a top-level page (root's child, not the calendar root)
    /// or a journal day — as opposed to a bullet that merely mentions one.
    func isPage(_ id: String) -> Bool {
        guard let node = doc?.nodes[id] else { return false }
        if node.cal == "day" { return true }
        return parentMap[id] == doc?.root && node.cal != "root"
    }

    /// Full-text search in the active graph → matching node ids.
    func search(_ query: String) async -> [String] {
        guard let api, let graphID = activeGraph?.id,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return (try? await api.search(graphID: graphID, query: query)) ?? []
    }

    /// Meaning-based search (web parity: the `~` mode). Returns the ids in relevance
    /// order plus, when the server has no embedder, a message for the UI to show.
    func semanticSearch(_ query: String) async -> (ids: [String], unavailable: String?) {
        guard let api, let graphID = activeGraph?.id,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return ([], nil) }
        do {
            return (try await api.semanticSearch(graphID: graphID, query: query), nil)
        } catch let e as RhizomeAPI.APIError where e.status == 501 {
            return ([], "Semantic search is not set up on this server.")
        } catch {
            return ([], "Semantic search failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Reference index

    /// The whole doc's backlinks, derived in ONE pass — see `refIndex`.
    struct RefIndex {
        /// target page id → the node ids linking it (`<a href="#/n/…">`), sorted
        var linked: [String: [String]] = [:]
        /// journal day id → node ids that name the day in plain text without linking it, sorted
        var unlinkedDays: [String: [String]] = [:]
    }

    @ObservationIgnored private var refIndexCache: RefIndex?
    @ObservationIgnored private var refIndexStale = true

    /// Mark the reference index dirty — called from `send`, the funnel every doc mutation
    /// passes through, and from `reindex` when the doc is reloaded wholesale.
    private func invalidateRefIndex() { refIndexStale = true; docRevision &+= 1 }

    // MARK: - Live queries

    /// Bumped on every doc mutation (alongside the ref index) — the live-query cache key.
    @ObservationIgnored private var docRevision = 0
    @ObservationIgnored private var queryCache: [String: (rev: Int, text: String, result: LiveQueryResult)] = [:]

    /// The evaluated `{{query:…}}` in block `id`, cached per doc revision and query text. Like
    /// `refIndex`, a cached result is kept while a bullet has focus: re-running every query on
    /// screen after each debounced keystroke flush would put doc-wide passes on the typing path.
    /// The block's own text is part of the key, so editing the query itself always re-runs it.
    func liveQuery(_ id: String, text: String) -> LiveQueryResult {
        guard let doc else { return LiveQueryResult() }
        if let c = queryCache[id], c.text == text, c.rev == docRevision || editingID != nil { return c.result }
        // a fresh engine per evaluation: holding one would pin a copy of the doc, and the next
        // edit would then copy the whole node dictionary (copy-on-write)
        let result = LiveQueryEngine(doc: doc, parentMap: parentMap).run(text: text, selfID: id)
        queryCache[id] = (docRevision, text, result)
        return result
    }

    /// Backlinks for every page at once. The Journal asks for the references of EVERY day it
    /// renders, so deriving them per day meant a full `doc.nodes` pass per day; this is a single
    /// pass, and each day is then a dictionary lookup.
    ///
    /// While a bullet has focus the index is deliberately NOT rebuilt: backlinks needn't track a
    /// half-typed word, and rebuilding on every debounced flush would put a doc-wide pass back
    /// on the typing path. `blurred()` clears `editingID`, so the next read refreshes it.
    var refIndex: RefIndex {
        if let c = refIndexCache, !refIndexStale || editingID != nil { return c }
        let built = buildRefIndex()
        refIndexCache = built
        refIndexStale = editingID != nil    // built mid-edit → still refresh once the caret leaves
        return built
    }

    /// Journal day titles are rigidly shaped ("August 4th, 2026"), so one regex finds mentions of
    /// ANY day — that's what makes the unlinked pass doc-wide instead of once per day.
    private static let dayTitleRE = try? NSRegularExpression(
        pattern: #"(?:january|february|march|april|may|june|july|august|september|october|november|december) \d{1,2}(?:st|nd|rd|th), \d{4}"#
    )
    private static let hrefRE = try? NSRegularExpression(pattern: "#/n/([A-Za-z0-9_-]+)")

    private func buildRefIndex() -> RefIndex {
        guard let doc else { return RefIndex() }
        var linked: [String: Set<String>] = [:]
        var unlinked: [String: Set<String>] = [:]
        // plainCache (and therefore the titles we match against) is lowercased
        var dayByTitle: [String: String] = [:]
        for d in journalDays {
            dayByTitle[d.title.lowercased()] = d.id
            // a day whose own text was edited away from the canonical label still matches under
            // the text it actually carries (as long as that is date-shaped)
            if let own = plainCache[d.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !own.isEmpty {
                dayByTitle[own] = d.id
            }
        }

        for (id, node) in doc.nodes {
            guard let text = node.text, !text.isEmpty else { continue }
            var links = Set<String>()
            if text.contains("#/n/"), let re = Self.hrefRE {
                let ns = text as NSString
                re.enumerateMatches(in: text, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
                    guard let m else { return }
                    links.insert(ns.substring(with: m.range(at: 1)))
                }
                for target in links where target != id { linked[target, default: []].insert(id) }
            }
            // unlinked mentions of a journal day: date-shaped text this node doesn't already link
            guard !dayByTitle.isEmpty, let re = Self.dayTitleRE else { continue }
            let plain = plainCache[id] ?? RichText.plain(text, doc: doc).lowercased()
            guard plain.contains(", 20") else { continue }   // cheap prefilter — no year, no title
            let ns = plain as NSString
            re.enumerateMatches(in: plain, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
                guard let m, let day = dayByTitle[ns.substring(with: m.range)],
                      day != id, !links.contains(day) else { return }
                unlinked[day, default: []].insert(id)
            }
        }
        return RefIndex(linked: linked.mapValues { $0.sorted() },
                        unlinkedDays: unlinked.mapValues { $0.sorted() })
    }

    /// Node ids whose text links to `pageID` (Roam-style backlinks). Links are
    /// stored as `<a href="#/n/<id>">…</a>`.
    func linkedReferences(to pageID: String) -> [String] { refIndex.linked[pageID] ?? [] }

    /// Node ids whose plain text mentions the page's name but don't link to it.
    func unlinkedReferences(to pageID: String) -> [String] {
        guard let doc else { return [] }
        // journal days come straight out of the index (their titles are date-shaped)
        if doc.nodes[pageID]?.cal == "day" { return refIndex.unlinkedDays[pageID] ?? [] }
        // a normal page's name is arbitrary text → still a scan, but only for the page on screen
        let name = (plainCache[pageID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count >= 3 else { return [] }
        let linkNeedle = "#/n/\(pageID)"
        return doc.nodes.compactMap { id, node -> String? in
            guard id != pageID, let t = node.text, !t.contains(linkNeedle) else { return nil }
            return (plainCache[id] ?? "").contains(name) ? id : nil
        }.sorted()
    }

    /// The page (top-level node, or the journal day) that contains `id`.
    func pageOf(_ id: String) -> String {
        var cur = id
        var guardN = 0
        while let p = parentMap[cur], guardN < 50 {
            if p == doc?.root { return cur }
            if doc?.nodes[p]?.cal == "day" { return p }
            cur = p; guardN += 1
        }
        return cur
    }

    func linkedRefGroups(to pageID: String) -> [RefGroup] { groupRefs(linkedReferences(to: pageID)) }
    func unlinkedRefGroups(to pageID: String) -> [RefGroup] { groupRefs(unlinkedReferences(to: pageID)) }

    private func groupRefs(_ ids: [String]) -> [RefGroup] {
        var byPage: [String: [String]] = [:]
        var order: [String] = []
        for id in ids {
            let page = pageOf(id)
            if byPage[page] == nil { order.append(page) }
            byPage[page, default: []].append(id)
        }
        return order.map { page in
            RefGroup(pageID: page,
                     pageName: RichText.plain(doc?.nodes[page]?.text ?? "", doc: doc),
                     refs: byPage[page] ?? [])
        }
    }

    /// The path from `pageID` down to `id`, exclusive at both ends — the trail shown above a
    /// reference row (web parity). Empty when the block sits directly under the page, which is
    /// the common case and needs no trail. Two blocks that read the same on one page (the
    /// Roadmap's "August 4th, 2026" under both Web and App) are only told apart by this.
    func refCrumbs(of id: String, under pageID: String) -> [String] {
        var trail: [String] = []
        var cur = parentMap[id]
        var guardN = 0
        while let node = cur, node != pageID, node != doc?.root, guardN < 20 {
            let text = RichText.plain(doc?.nodes[node]?.text ?? "", doc: doc)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { trail.append(text.count > 48 ? text.prefix(47) + "…" : text) }
            cur = parentMap[node]
            guardN += 1
        }
        guard cur == pageID else { return [] }   // not actually under that page → nothing to trace
        return trail.reversed()
    }

    /// A " › "-joined trail of ancestor texts, for search-result context.
    func breadcrumb(of id: String) -> String {
        var trail: [String] = []
        var cur = parentMap[id]
        var guardCount = 0
        while let node = cur, node != doc?.root, guardCount < 20 {
            let text = RichText.plain(doc?.nodes[node]?.text ?? "", doc: doc)
            if !text.isEmpty { trail.append(text) }
            cur = parentMap[node]
            guardCount += 1
        }
        return trail.reversed().joined(separator: " › ")
    }

    func toggleCollapse(_ id: String) {
        guard let node = doc?.nodes[id] else { return }
        let next = !(node.collapsed ?? false)
        doc?.nodes[id]?.collapsed = next
        send([Op(kind: "update", node: id, hlc: clock.stamp(), patch: ["collapsed": .bool(next)])])
    }

    func toggleDone(_ id: String) {
        flushCurrent()
        guard let node = doc?.nodes[id] else { return }
        let next = !(node.done ?? false)
        doc?.nodes[id]?.done = next
        if next { Haptics.success() } else { Haptics.impact(.light) }
        send([Op(kind: "update", node: id, hlc: clock.stamp(), patch: ["done": .bool(next)])])
    }

    /// Turn a bullet into a checkable to-do item and back (web `opSetFormat(id,'todo')`).
    func toggleTodo(_ id: String) {
        guard let node = doc?.nodes[id] else { return }
        if node.format == "todo" {
            doc?.nodes[id]?.format = nil
            send([Op(kind: "update", node: id, hlc: clock.stamp(), unset: ["format"])])
        } else {
            doc?.nodes[id]?.format = "todo"
            send([Op(kind: "update", node: id, hlc: clock.stamp(), patch: ["format": .string("todo")])])
        }
    }

    /// Set (or, with nil, clear) a node's block format — the slash menu's block types
    /// (h1/h2/h3/quote/codeblock/divider/todo), matching the web `opSetFormat`.
    func setFormat(_ id: String, _ fmt: String?) {
        flushCurrent()
        guard doc?.nodes[id] != nil else { return }
        // toggle off if the same format is chosen again (like the desktop)
        let value = (fmt != nil && doc?.nodes[id]?.format == fmt) ? nil : fmt
        doc?.nodes[id]?.format = value
        if let value {
            send([Op(kind: "update", node: id, hlc: clock.stamp(), patch: ["format": .string(value)])])
        } else {
            send([Op(kind: "update", node: id, hlc: clock.stamp(), unset: ["format"])])
        }
    }

    /// Duplicate a bullet as the next sibling (text + format + done; no children), like the
    /// desktop's Duplicate.
    func duplicate(_ id: String) {
        flushCurrent()
        guard let node = doc?.nodes[id], let parent = parentMap[id],
              let idx = doc?.nodes[parent]?.children?.firstIndex(of: id) else { return }
        let newID = clock.newID()
        var copy = RNode(text: node.text, children: [])
        copy.format = node.format
        copy.done = node.done
        doc?.nodes[newID] = copy
        doc?.nodes[parent]?.children?.insert(newID, at: idx + 1)
        parentMap[newID] = parent
        var data: [String: JSONValue] = ["text": .string(node.text ?? "")]
        if let f = node.format { data["format"] = .string(f) }
        if node.done == true { data["done"] = .bool(true) }
        send([Op(kind: "insert", node: newID, hlc: clock.stamp(), parent: parent, ord: idx + 1, data: data)])
    }

    /// Copy a web deep-link to this bullet (`<server>/#/n/<id>`) to the clipboard.
    func copyNodeLink(_ id: String) {
        let base = serverURLString.trimmingCharacters(in: .whitespaces)
        UIPasteboard.general.string = base.isEmpty ? "#/n/\(id)" : "\(base)/#/n/\(id)"
        Haptics.success()
    }

    /// Absolute URL of an uploaded `/files/…` attachment (loaded with the shared session cookie).
    func fileURL(_ path: String) -> URL? {
        guard let base = api?.baseURL else { return nil }
        return URL(string: path, relativeTo: base)?.absoluteURL
    }

    /// Encode a node's `files` list as an op patch value (carrying size when known).
    private func filesJSON(_ files: [RFile]) -> JSONValue {
        .array(files.map { f in
            var o: [String: JSONValue] = ["url": .string(f.url), "name": .string(f.name ?? ""), "type": .string(f.type ?? "")]
            if let s = f.size { o["size"] = .double(s) }
            return .object(o)
        })
    }

    /// Remove one attachment from a node, syncing the shortened (or cleared) `files` list.
    func removeFile(_ url: String, from id: String) {
        guard var files = doc?.nodes[id]?.files else { return }
        files.removeAll { $0.url == url }
        doc?.nodes[id]?.files = files.isEmpty ? nil : files
        if files.isEmpty {
            send([Op(kind: "update", node: id, hlc: clock.stamp(), unset: ["files"])])
        } else {
            send([Op(kind: "update", node: id, hlc: clock.stamp(), patch: ["files": filesJSON(files)])])
        }
    }

    /// Upload image/file bytes and attach them to a node, syncing the new `files` list.
    /// Bullets whose image is currently uploading (drives a spinner in the row).
    var uploadingNodes: Set<String> = []

    func attachFile(_ data: Data, name: String, contentType: String, to id: String) async {
        guard let api, doc?.nodes[id] != nil else { return }
        uploadingNodes.insert(id)
        defer { uploadingNodes.remove(id) }
        do {
            let file = try await api.upload(data, name: name, contentType: contentType)
            applyFile(file, to: id)
        } catch {
            notice = String(describing: error)   // surface the reason (e.g. a storage-quota block)
        }
    }

    /// Attach an already-uploaded file (from the asset manager) to the current bullet.
    func attachAsset(_ asset: RAsset, to id: String) {
        // strip a stored `<uid>-` prefix so a re-used file gets a clean label
        let clean = (asset.name ?? "image").replacingOccurrences(of: #"^[a-z0-9]{6,}-"#, with: "", options: .regularExpression)
        applyFile(RFile(url: asset.url, name: clean, type: asset.type, size: asset.size), to: id)
    }

    /// Append a file to a bullet's `files`, label an empty bullet with its name, and sync.
    private func applyFile(_ file: RFile, to id: String) {
        guard doc?.nodes[id] != nil else { return }
        var files = doc?.nodes[id]?.files ?? []
        files.append(file)
        doc?.nodes[id]?.files = files
        var patch: [String: JSONValue] = ["files": filesJSON(files)]
        // give an otherwise-empty image bullet a text label (the file name) so it isn't a blank
        // node you can accidentally delete, and so there's something to place the cursor on
        if RichText.plain(doc?.nodes[id]?.text ?? "", doc: doc).trimmingCharacters(in: .whitespaces).isEmpty {
            let label = file.name ?? "image"
            doc?.nodes[id]?.text = label
            patch["text"] = .string(label)
            // if this bullet is open in the editor, keep the buffer in sync so its blur/flush
            // doesn't wipe the label straight back out, and reload the field to show it
            if editingID == id { editText = label; editorReload?() }
        }
        send([Op(kind: "update", node: id, hlc: clock.stamp(), patch: patch)])
    }

    // MARK: - Asset manager

    var assets: [RAsset] = []
    var orphans: [RAsset] = []

    func loadAssets() async {
        guard let api, let graphID = activeGraph?.id else { return }
        do { assets = try await api.assets(graphID: graphID) } catch { errorMessage = String(describing: error) }
        do { orphans = try await api.orphans(graphID: graphID) } catch { orphans = [] }   // owner-only → may 403
    }

    func deleteAsset(_ url: String) async {
        guard let api, let graphID = activeGraph?.id else { return }
        do {
            try await api.deleteAsset(graphID: graphID, url: url)
            await loadDoc()        // server stripped the refs + broadcast; refresh our doc
            await loadAssets()
        } catch { errorMessage = String(describing: error) }
    }

    func deleteOrphans(_ names: [String]) async {
        guard let api, let graphID = activeGraph?.id else { return }
        do { try await api.deleteOrphans(graphID: graphID, names: names); await loadAssets() }
        catch { errorMessage = String(describing: error) }
    }

    /// Rename an in-use file (updates its `name` on every note that references it).
    func renameAsset(_ url: String, to name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let api, let graphID = activeGraph?.id, !trimmed.isEmpty else { return }
        do {
            try await api.renameAsset(graphID: graphID, url: url, name: trimmed)
            await loadDoc()
            await loadAssets()
        } catch { errorMessage = String(describing: error) }
    }

    /// Rename an unused file on disk.
    func renameOrphan(_ name: String, to newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let api, let graphID = activeGraph?.id, !trimmed.isEmpty else { return }
        do { try await api.renameOrphan(graphID: graphID, name: name, newName: trimmed); await loadAssets() }
        catch { errorMessage = String(describing: error) }
    }

    /// Insert an existing (e.g. unused) file into a note as a new image bullet at its end.
    func insertImage(_ asset: RAsset, into parentID: String) async {
        guard doc?.nodes[parentID] != nil, let newID = insertChild(of: parentID) else { return }
        let file = RFile(url: asset.url, name: asset.name, type: asset.type, size: asset.size)
        doc?.nodes[newID]?.files = [file]
        // label the new bullet with the file name (strip the stored `<uid>-` prefix) so it isn't empty
        let label = (asset.name ?? "image").replacingOccurrences(of: #"^[a-z0-9]{6,}-"#, with: "", options: .regularExpression)
        doc?.nodes[newID]?.text = label
        send([Op(kind: "update", node: newID, hlc: clock.stamp(), patch: ["files": filesJSON([file]), "text": .string(label)])])
        await loadAssets()   // the file is now referenced → moves from Unused to In use
    }

    // MARK: - Page history

    /// The page id used for version history (top-level page or journal day) — mirrors the server's
    /// pageIdOf, including the case where `id` is itself the day/page node.
    func historyPageOf(_ id: String) -> String? {
        guard let doc else { return nil }
        var cur: String? = id
        while let c = cur {
            guard let n = doc.nodes[c] else { return nil }
            if n.cal == "day" { return c }
            guard let p = parentMap[c] else { return nil }
            if p == doc.root { return n.cal == "root" ? nil : c }
            cur = p
        }
        return nil
    }

    func historyVersions(_ pageID: String) async -> [RHistoryVersion] {
        guard let api, let g = activeGraph?.id else { return [] }
        return (try? await api.history(graphID: g, pageID: pageID)) ?? []
    }

    func historyDoc(_ pageID: String, _ versionID: Int) async -> RDoc? {
        guard let api, let g = activeGraph?.id else { return nil }
        return try? await api.historyDoc(graphID: g, pageID: pageID, versionID: versionID)
    }

    func restorePage(_ pageID: String, versionID: Int) async {
        guard let api, let g = activeGraph?.id else { return }
        do {
            _ = try await api.restore(graphID: g, pageID: pageID, versionID: versionID, device: clock.device, deviceName: deviceName)
            await loadDoc()
        } catch { errorMessage = String(describing: error) }
    }

    /// Formats a new line inherits from the line it was split off, so a list stays a list
    /// (web parity: `app.js` carries `todo`/`number` across an Enter-split).
    private static let listFormats: Set<String> = ["todo", "number"]

    /// Insert a new empty sibling after `id`; returns its id (to focus it).
    @discardableResult
    func insertSibling(after id: String) -> String? {
        guard let parent = parentMap[id] else { return nil }
        let index = ((doc?.nodes[parent]?.children?.firstIndex(of: id)) ?? -1) + 1
        let inherited = doc?.nodes[id]?.format.flatMap { Self.listFormats.contains($0) ? $0 : nil }
        return insert(parent: parent, ord: index, format: inherited)
    }

    @discardableResult
    func insertChild(of parent: String) -> String? {
        guard doc?.nodes[parent] != nil else { return nil }
        return insert(parent: parent, ord: doc?.nodes[parent]?.children?.count ?? 0)
    }

    /// Guarantee a page has at least one bullet to type into. A page created via a link (or a
    /// fresh page) starts with zero children, which renders as an empty outline with nothing to
    /// tap. Mirrors the journal's starter-bullet behaviour (see `ensureDay`).
    @discardableResult
    func ensureFirstBullet(of pageID: String) -> String? {
        guard let node = doc?.nodes[pageID], node.children?.isEmpty ?? true else { return nil }
        return insertChild(of: pageID)
    }

    /// Whether a bullet carries the `#Log` tag — its new children get an HH:mm stamp
    /// (web parity; toggled by the shared `logTimestamp` pref).
    func isLogBullet(_ id: String?) -> Bool {
        guard let id, let text = doc?.nodes[id]?.text else { return false }
        let plain = RichText.plain(text, doc: doc)
        return plain.range(of: #"(^|[\s(])#log(\b|$)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The stamp a new child of `parent` starts with: "HH:mm " under a #Log bullet, else "".
    func logStamp(for parent: String) -> String {
        guard logTimestamp, isLogBullet(parent) else { return "" }
        let p = Calendar.current.dateComponents([.hour, .minute], from: Date())
        return String(format: "%02d:%02d ", p.hour ?? 0, p.minute ?? 0)
    }

    @discardableResult
    private func insert(parent: String, ord: Int, format: String? = nil, text presetText: String? = nil) -> String {
        let id = clock.newID()
        let text = presetText ?? Self.escapeHTML(logStamp(for: parent))
        doc?.nodes[id] = RNode(text: text, children: [], format: format)
        if doc?.nodes[parent]?.children == nil { doc?.nodes[parent]?.children = [] }
        let clamped = min(ord, doc?.nodes[parent]?.children?.count ?? 0)
        doc?.nodes[parent]?.children?.insert(id, at: clamped)
        parentMap[id] = parent
        var data: [String: JSONValue] = ["text": .string(text)]
        if let format { data["format"] = .string(format) }
        send([Op(kind: "insert", node: id, hlc: clock.stamp(), parent: parent, ord: ord, data: data)])
        return id
    }

    /// The most recent modified time across a page and its whole subtree (server-set `m`, ms).
    func lastModified(of id: String) -> Date? {
        guard let doc else { return nil }
        var best: Double = 0
        var stack = [id]
        while let cur = stack.popLast() {
            if let m = doc.nodes[cur]?.m, m > best { best = m }
            stack.append(contentsOf: doc.nodes[cur]?.children ?? [])
        }
        return best > 0 ? Date(timeIntervalSince1970: best / 1000) : nil
    }

    func delete(_ id: String) {
        guard let doc else { return }
        Haptics.impact(.rigid)
        var toRemove: Set<String> = []
        var stack = [id]
        while let cur = stack.popLast() {
            toRemove.insert(cur)
            stack.append(contentsOf: doc.nodes[cur]?.children ?? [])
        }
        if let parent = parentMap[id] { self.doc?.nodes[parent]?.children?.removeAll { $0 == id } }
        for node in toRemove { self.doc?.nodes.removeValue(forKey: node); parentMap.removeValue(forKey: node) }
        if editingID == id { editingID = nil }
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        send([Op(kind: "delete", node: id, hlc: clock.stamp(), ts: ts)])
    }

    // MARK: - Multi-select

    /// Bullets picked in selection mode (swipe → Select, or `/select`). Non-empty = selection
    /// mode: a tap on a row toggles it and the bottom bar shows the bulk actions.
    var selectedIDs: Set<String> = []
    var isSelecting: Bool { !selectedIDs.isEmpty }

    func startSelection(_ id: String) {
        if editingID != nil { endEditing() }
        selectedIDs = [id]
        Haptics.impact(.medium)
    }

    func toggleSelected(_ id: String) {
        if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
        Haptics.impact(.light)
    }

    func clearSelection() { selectedIDs = [] }

    /// The selected bullets in document order, without any whose ancestor is selected too
    /// (that one already carries them along).
    private func selectionRoots() -> [String] {
        guard let doc else { return [] }
        var out: [String] = []
        func walk(_ id: String) {
            for c in doc.nodes[id]?.children ?? [] {
                if selectedIDs.contains(c) { out.append(c) } else { walk(c) }
            }
        }
        walk(doc.root)
        return out
    }

    /// Indent each selected bullet; a run of selected siblings moves together under the
    /// bullet above the run (web behaviour). A run whose first bullet can't indent stays put.
    func indentSelection() {
        flushCurrent()
        var stuck: Set<String> = []
        for id in selectionRoots() {
            guard let parent = parentMap[id], let sibs = doc?.nodes[parent]?.children,
                  let idx = sibs.firstIndex(of: id) else { continue }
            if idx == 0 || stuck.contains(sibs[idx - 1]) { stuck.insert(id); continue }
            indent(id)
        }
        Haptics.impact(.light)
    }

    /// Outdent each selected bullet. Bottom-up, so siblings keep their order after the parent.
    func outdentSelection() {
        flushCurrent()
        for id in selectionRoots().reversed() { outdent(id) }
        Haptics.impact(.light)
    }

    /// Mark all done, or all not done if every selected bullet already is.
    func toggleDoneSelection() {
        flushCurrent()
        let ids = selectionRoots()
        let next = !ids.allSatisfy { doc?.nodes[$0]?.done ?? false }
        var ops: [Op] = []
        for id in ids where (doc?.nodes[id]?.done ?? false) != next {
            doc?.nodes[id]?.done = next
            ops.append(Op(kind: "update", node: id, hlc: clock.stamp(), patch: ["done": .bool(next)]))
        }
        if next { Haptics.success() } else { Haptics.impact(.light) }
        if !ops.isEmpty { send(ops) }
    }

    /// Copy the selected bullets with their children as an indented plain-text list.
    func copySelection() {
        guard let doc else { return }
        var lines: [String] = []
        func emit(_ id: String, _ depth: Int) {
            let text = RichText.plain(doc.nodes[id]?.text ?? "", doc: doc)
            lines.append(String(repeating: "    ", count: depth) + "- " + text)
            for c in doc.nodes[id]?.children ?? [] { emit(c, depth + 1) }
        }
        for id in selectionRoots() { emit(id, 0) }
        UIPasteboard.general.string = lines.joined(separator: "\n")
        Haptics.success()
        clearSelection()
    }

    func deleteSelection() {
        for id in selectionRoots() { delete(id) }
        clearSelection()
    }

    /// Tab: become the last child of the previous sibling.
    func indent(_ id: String) {
        flushCurrent()
        guard let parent = parentMap[id],
              let sibs = doc?.nodes[parent]?.children,
              let idx = sibs.firstIndex(of: id), idx > 0 else { return }
        move(id, to: sibs[idx - 1], ord: doc?.nodes[sibs[idx - 1]]?.children?.count ?? 0)
    }

    /// Shift-Tab: become a sibling of the parent, just after it.
    func outdent(_ id: String) {
        flushCurrent()
        guard let parent = parentMap[id], let grand = parentMap[parent] else { return }
        let index = ((doc?.nodes[grand]?.children?.firstIndex(of: parent)) ?? -1) + 1
        move(id, to: grand, ord: index)
    }

    /// Level 1 under a #Log bullet carries a timestamp, deeper levels don't — so a move
    /// between levels works both ways: indenting away from #Log drops the stamp, outdenting
    /// back up to #Log adds one with the current time. (Web parity.)
    private func syncStampOnMove(_ id: String, to newParent: String) {
        guard logTimestamp, let raw = doc?.nodes[id]?.text else { return }
        let plain = RichText.plain(raw, doc: doc)
        let has = plain.range(of: #"^\d{2}:\d{2}\s"#, options: .regularExpression) != nil
        let wants = isLogBullet(newParent)
        guard has != wants else { return }
        var next = raw
        if wants {
            next = Self.escapeHTML(logStamp(for: newParent)) + raw
        } else if let re = try? NSRegularExpression(pattern: #"^(\d{2}:\d{2})(\s|&nbsp;)+"#) {
            let ns = raw as NSString
            next = re.stringByReplacingMatches(in: raw, range: NSRange(location: 0, length: ns.length), withTemplate: "")
        }
        guard next != raw else { return }
        doc?.nodes[id]?.text = next
        if editingID == id { editText = next; editorReload?() }
        send([Op(kind: "update", node: id, hlc: clock.stamp(), patch: ["text": .string(next)])])
    }

    private func move(_ id: String, to newParent: String, ord: Int) {
        guard parentMap[id] != nil, doc?.nodes[newParent] != nil else { return }
        syncStampOnMove(id, to: newParent)
        if let old = parentMap[id] { doc?.nodes[old]?.children?.removeAll { $0 == id } }
        if doc?.nodes[newParent]?.children == nil { doc?.nodes[newParent]?.children = [] }
        let clamped = min(ord, doc?.nodes[newParent]?.children?.count ?? 0)
        doc?.nodes[newParent]?.children?.insert(id, at: clamped)
        parentMap[id] = newParent
        send([Op(kind: "move", node: id, hlc: clock.stamp(), parent: newParent, ord: ord)])
    }

    /// Swap a bullet with its previous sibling (move up within its parent).
    func moveUp(_ id: String) {
        flushCurrent()
        guard let parent = parentMap[id], let idx = doc?.nodes[parent]?.children?.firstIndex(of: id), idx > 0 else { return }
        move(id, to: parent, ord: idx - 1)
        Haptics.impact(.light)
    }

    /// Swap a bullet with its next sibling (move down within its parent).
    func moveDown(_ id: String) {
        flushCurrent()
        guard let parent = parentMap[id], let sibs = doc?.nodes[parent]?.children,
              let idx = sibs.firstIndex(of: id), idx < sibs.count - 1 else { return }
        move(id, to: parent, ord: idx + 1)
        Haptics.impact(.light)
    }

    /// The 1-based number for a `format == "number"` bullet — its position within the current
    /// run of consecutive numbered siblings (so numbered lists count 1, 2, 3…).
    func numberedIndex(of id: String) -> Int? {
        guard doc?.nodes[id]?.format == "number",
              let parent = parentMap[id], let sibs = doc?.nodes[parent]?.children,
              let idx = sibs.firstIndex(of: id) else { return nil }
        var n = 1, i = idx - 1
        while i >= 0, doc?.nodes[sibs[i]]?.format == "number" { n += 1; i -= 1 }
        return n
    }

    /// Quick-capture into today's journal Inbox (server creates today if needed).
    func captureToday(_ text: String) async {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let api, !body.isEmpty else { return }
        let line: String
        if captureTimestamp {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "HH:mm"
            line = "\(f.string(from: Date())) \(body)"
        } else {
            line = body
        }
        do {
            try await api.capture(line, deviceName: deviceName, bullet: captureBullet)
            await loadDoc()
        } catch {
            // Quick capture was the one writing path that went straight to the server, with no
            // queue behind it: offline, the note was gone the moment the sheet closed (the field
            // is cleared at the call site) and all the user got was an error string. Everything
            // else in the app survives a week in a fjord; this now does too.
            captureLocally(line)
            isOffline = true
        }
    }

    /// Build the capture the server would have built — today → capture bullet → the line — out
    /// of ordinary insert ops, so it rides the outbox like every other edit. Deliberately does
    /// *not* prune the day's empty starter bullet the way the server's `captureText` does: a
    /// blank line is worth less than the risk of dropping one someone is typing into.
    private func captureLocally(_ line: String) {
        ensureToday()
        let now = Date()
        guard let day = journalDays.first(where: { Calendar.current.isDate($0.date, inSameDayAs: now) })?.id,
              let doc else { return }
        let want = captureBullet.trimmingCharacters(in: .whitespaces).lowercased()
        let bullet = (doc.nodes[day]?.children ?? []).first {
            RichText.plain(doc.nodes[$0]?.text ?? "", doc: doc)
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == want
        } ?? insert(parent: day, ord: doc.nodes[day]?.children?.count ?? 0,
                    text: Self.escapeHTML(captureBullet))
        let ord = self.doc?.nodes[bullet]?.children?.count ?? 0
        insert(parent: bullet, ord: ord, text: Self.escapeHTML(line))
        refreshWidgetSnapshot()
    }

    /// Handle a `rhizome://` deep link (e.g. from the Home Screen widget).
    func handleURL(_ url: URL) {
        guard url.scheme == "rhizome" else { return }
        if url.host == "capture" { pendingCapture = true }
    }

    /// Publish today's capture-bullet items to the App Group so the medium widget can show them,
    /// then ask WidgetKit to reload. Cheap; called after the doc loads and when the bullet changes.
    func refreshWidgetSnapshot() {
        AppGroup.setCaptureBullet(captureBullet)
        var items: [String] = []
        var total = 0
        if let doc {
            let p = Calendar.current.dateComponents([.year, .month, .day], from: Date())
            if let y = p.year, let m = p.month, let d = p.day {
                let cd = String(format: "%04d-%02d-%02d", y, m, d)
                let want = captureBullet.trimmingCharacters(in: .whitespaces).lowercased()
                if let dayID = doc.nodes.first(where: { $0.value.cal == "day" && $0.value.cd == cd })?.key,
                   let bulletID = (doc.nodes[dayID]?.children ?? []).first(where: {
                       RichText.plain(doc.nodes[$0]?.text ?? "", doc: doc).trimmingCharacters(in: .whitespaces).lowercased() == want
                   }) {
                    // Newest entries first (older ones fall off), with each entry's sub-bullets
                    // indented beneath it. depth is encoded as "<depth>\t<text>". Cap at a handful
                    // of lines for the medium size; `total` counts all entries for the "+N more" hint.
                    let entries = doc.nodes[bulletID]?.children ?? []
                    total = entries.count
                    let limit = 8
                    func collect(_ id: String, _ depth: Int) {
                        guard items.count < limit else { return }
                        let t = RichText.plain(doc.nodes[id]?.text ?? "", doc: doc).trimmingCharacters(in: .whitespaces)
                        let childDepth: Int
                        if t.isEmpty { childDepth = depth } else { items.append("\(depth)\t\(t)"); childDepth = depth + 1 }
                        for c in doc.nodes[id]?.children ?? [] {
                            if items.count >= limit { break }
                            collect(c, childDepth)
                        }
                    }
                    for entryID in entries.reversed() {   // newest first
                        if items.count >= limit { break }
                        collect(entryID, 0)
                    }
                }
            }
        }
        AppGroup.setWidgetItems(items)
        AppGroup.setWidgetTotal(total)
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: - Journal: ensure today exists

    private var ensuredDay: String?   // cd we've already created/confirmed this session

    /// Make sure today's journal day exists so it shows up (and is writable) the moment
    /// the day rolls over — the native equivalent of the web app auto-creating today when
    /// you open the daily view. Builds the calendar root → year → month → day chain as
    /// needed (find-or-create by title), plus one empty bullet to type into. Idempotent.
    func ensureToday() {
        guard let doc else { return }
        let root = doc.root
        let cal = Calendar.current
        let now = Date()
        let parts = cal.dateComponents([.year, .month, .day], from: now)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return }
        let cd = String(format: "%04d-%02d-%02d", year, month, day)
        if ensuredDay == cd { return }

        let monthFmt = DateFormatter()
        monthFmt.locale = Locale(identifier: "en_US_POSIX")
        monthFmt.dateFormat = "MMMM"
        let monthName = monthFmt.string(from: now)
        let title = "\(monthName) \(day)\(Self.ordinalSuffix(day)), \(year)"   // "July 16th, 2026"

        // find days/months/years by their STABLE calendar fields (cd/cm/cy), not the editable title,
        // so renaming a day doesn't cause a duplicate to be created (matches the web). The lookup
        // goes through `journalDays` rather than the raw nodes so that when the doc does hold two
        // nodes for today, we adopt the same survivor the journal shows (and the server keeps).
        if let existing = journalDays.first(where: { cal.isDate($0.date, inSameDayAs: now) })?.id {
            // The day is already there (web app, an earlier session, or all its bullets were
            // deleted) — make sure it still has an empty bullet to type into, otherwise the day
            // renders with no rows and there's nothing to tap.
            if doc.nodes[existing]?.children?.isEmpty ?? true {
                _ = insertChild(of: existing)
            }
            ensuredDay = cd
            return
        }
        let calRootID = doc.nodes.first(where: { $0.value.cal == "root" })?.key
            ?? insertCalNode(parent: root, cal: "root", text: "Calendar")
        let yearID = childCalNode(of: calRootID, cal: "year", match: { $0.cy == year }, fallbackText: "\(year)")
            ?? insertCalNode(parent: calRootID, cal: "year", text: "\(year)", cy: year)
        let monthID = childCalNode(of: yearID, cal: "month", match: { $0.cm == month - 1 }, fallbackText: monthName)
            ?? insertCalNode(parent: yearID, cal: "month", text: monthName, cm: month - 1, cy: year)
        let dayID = insertCalNode(parent: monthID, cal: "day", text: title, cd: cd)
        // the #daily-template bullet's children seed the fresh day (web/server parity);
        // without a template, the plain empty starter bullet keeps the day writable
        if !applyDailyTemplate(to: dayID) { _ = insertChild(of: dayID) }
        ensuredDay = cd
    }

    private static let dailyTag = "#daily-template"

    /// The bullet whose children are the daily template. Plenty of bullets only MENTION the tag
    /// (the help page, a roadmap entry), so the template is the one that IS the tag and has
    /// children — and the pick must not depend on dictionary order: `nodes.first(where:)` walks a
    /// Swift Dictionary, whose order is randomly seeded per process, so a childless note that
    /// merely mentioned the tag silently won the race on 3 of 8 days (2026-08-24). Ordering rule
    /// mirrors the web/server: tag-only text first, then oldest, then id.
    private func dailyTemplateID(excluding dayID: String) -> String? {
        guard let doc else { return nil }
        let tagOnly = { (n: RNode) in
            RichText.plain(n.text ?? "", doc: doc)
                .replacingOccurrences(of: Self.dailyTag, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let cands = doc.nodes.filter { id, n in
            id != dayID
                && RichText.plain(n.text ?? "", doc: doc).contains(Self.dailyTag)
                && !(n.children ?? []).isEmpty
        }
        return cands.min { a, b in
            if tagOnly(a.value) != tagOnly(b.value) { return tagOnly(a.value) }
            if (a.value.c ?? 0) != (b.value.c ?? 0) { return (a.value.c ?? 0) < (b.value.c ?? 0) }
            return a.key < b.key
        }?.key
    }

    /// Deep-copy the children of the bullet tagged `#daily-template` into a fresh journal day.
    /// Returns false when no template exists (caller falls back to the empty starter bullet).
    private func applyDailyTemplate(to dayID: String) -> Bool {
        guard let tpl = dailyTemplateID(excluding: dayID),
              let kids = doc?.nodes[tpl]?.children, !kids.isEmpty else { return false }
        let base = doc?.nodes[dayID]?.cd ?? ""
        for child in kids { copySubtree(child, into: dayID, templateBase: base) }
        return true
    }

    /// Recursive copy with per-node insert ops (parents before children, like the web's
    /// cloneSubtree) — text, note, format and done travel; ids are fresh.
    /// With `templateBase` (the new day's `yyyy-MM-dd`) the template variables are expanded;
    /// `inputs` answers `<%INPUT%>`, `at` inserts at that index (default: append), `rootText`
    /// replaces the copied root's text, `onCursor` gets the copy that held `<%CURSOR%>`.
    @discardableResult
    private func copySubtree(_ srcID: String, into parent: String, templateBase: String? = nil,
                             inputs: [String: String]? = nil, at index: Int? = nil, rootText: String? = nil,
                             onCursor: ((String) -> Void)? = nil) -> String? {
        guard let src = doc?.nodes[srcID] else { return nil }
        let id = clock.newID()
        var text = rootText ?? src.text
        if let base = templateBase, !base.isEmpty, let t = text, TemplateVars.contains(t) {
            if TemplateVars.hasCursor(t) { onCursor?(id) }
            text = TemplateVars.expand(t, baseISO: base, inputs: inputs) { iso in
                self.doc?.nodes.first(where: { $0.value.cal == "day" && $0.value.cd == iso })?.key
            }
        }
        doc?.nodes[id] = RNode(text: text, note: src.note, children: [], done: src.done, format: src.format)
        if doc?.nodes[parent]?.children == nil { doc?.nodes[parent]?.children = [] }
        let count = doc?.nodes[parent]?.children?.count ?? 0
        let ord = min(max(index ?? count, 0), count)
        doc?.nodes[parent]?.children?.insert(id, at: ord)
        parentMap[id] = parent
        var data: [String: JSONValue] = ["text": .string(text ?? "")]
        if let note = src.note { data["note"] = .string(note) }
        if let format = src.format { data["format"] = .string(format) }
        if src.done == true { data["done"] = .bool(true) }
        send([Op(kind: "insert", node: id, hlc: clock.stamp(), parent: parent, ord: ord, data: data)])
        for child in src.children ?? [] {
            copySubtree(child, into: id, templateBase: templateBase, inputs: inputs, onCursor: onCursor)
        }
        return id
    }

    // MARK: - Templates (`/` → Template: …, web insertTemplate)

    /// A `#template` waiting for its `<%INPUT%>` answers (the outline shows an alert for it).
    struct TemplateRequest: Identifiable {
        let id = UUID()
        let templateID: String
        let targetID: String
        let questions: [String]      // labels as stored (HTML-escaped), each once
    }
    var templateRequest: TemplateRequest?

    /// Every bullet tagged `#template`, with its label (the text without the tag), like the web.
    func templates() -> [(id: String, label: String)] {
        guard let doc else { return [] }
        return doc.nodes.compactMap { id, n -> (id: String, label: String)? in
            let plain = RichText.plain(n.text ?? "", doc: doc)
            guard plain.contains("#template") else { return nil }
            let label = plain.replacingOccurrences(of: "#template", with: "").trimmingCharacters(in: .whitespaces)
            return (id, String((label.isEmpty ? "Untitled" : label).prefix(40)))
        }
        .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    /// Chosen from the `/` menu: ask the template's questions first, if it has any.
    func startTemplate(_ tplID: String, at targetID: String) {
        flushCurrent()
        var questions: [String] = []
        var stack = [tplID]
        while let cur = stack.popLast() {
            for q in TemplateVars.inputLabels(doc?.nodes[cur]?.text ?? "") where !questions.contains(q) { questions.append(q) }
            stack.append(contentsOf: (doc?.nodes[cur]?.children ?? []).reversed())
        }
        if questions.isEmpty { insertTemplate(tplID, at: targetID, inputs: [:]) }
        else { templateRequest = TemplateRequest(templateID: tplID, targetID: targetID, questions: questions) }
    }

    /// Copy the template after the current bullet — or in its place when that bullet is empty —
    /// expand its variables (dates relative to today) and put the caret at `<%CURSOR%>`.
    func insertTemplate(_ tplID: String, at targetID: String, inputs: [String: String]) {
        templateRequest = nil
        flushCurrent()
        guard let tpl = doc?.nodes[tplID], let parent = parentMap[targetID],
              let idx = doc?.nodes[parent]?.children?.firstIndex(of: targetID) else { return }
        let target = doc?.nodes[targetID]
        let replace = RichText.plain(target?.text ?? "", doc: doc).trimmingCharacters(in: .whitespaces).isEmpty
            && (target?.children ?? []).isEmpty
        let rootText = (tpl.text ?? "").replacingOccurrences(of: "#template", with: "")
            .replacingOccurrences(of: #"<(span|a)\b[^>]*></\1>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        if replace { editingID = nil; delete(targetID) }
        var cursorID: String?
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        guard let copy = copySubtree(tplID, into: parent, templateBase: f.string(from: Date()), inputs: inputs,
                                     at: replace ? idx : idx + 1, rootText: rootText,
                                     onCursor: { if cursorID == nil { cursorID = $0 } }) else { return }
        beginEdit(cursorID ?? copy)   // the caret lands at the end of that bullet
    }

    private func childCalNode(of parent: String, cal: String, match: (RNode) -> Bool, fallbackText: String) -> String? {
        doc?.nodes[parent]?.children?.first {
            guard let n = doc?.nodes[$0], n.cal == cal else { return false }
            return match(n) || n.text == fallbackText   // fallback for older nodes lacking cm/cy
        }
    }

    /// Append a calendar node (root/year/month/day) under `parent`, storing the stable calendar
    /// fields (cd/cm/cy) both locally and in the insert op so day identity survives title edits.
    @discardableResult
    private func insertCalNode(parent: String, cal: String, text: String,
                               cd: String? = nil, cm: Int? = nil, cy: Int? = nil) -> String {
        let id = clock.newID()
        doc?.nodes[id] = RNode(text: text, children: [], cal: cal, cd: cd, cm: cm, cy: cy)
        if doc?.nodes[parent]?.children == nil { doc?.nodes[parent]?.children = [] }
        let ord = doc?.nodes[parent]?.children?.count ?? 0
        doc?.nodes[parent]?.children?.append(id)
        parentMap[id] = parent
        var data: [String: JSONValue] = ["text": .string(text), "cal": .string(cal)]
        if let cd { data["cd"] = .string(cd) }
        if let cm { data["cm"] = .int(cm) }
        if let cy { data["cy"] = .int(cy) }
        send([Op(kind: "insert", node: id, hlc: clock.stamp(), parent: parent, ord: ord, data: data)])
        return id
    }

    private static func ordinalSuffix(_ n: Int) -> String {
        if (11...13).contains(n % 100) { return "th" }
        switch n % 10 { case 1: return "st"; case 2: return "nd"; case 3: return "rd"; default: return "th" }
    }

    enum SyncState { case synced, syncing, error }
    private var outbox: [Op] = []
    private var sending = false
    private(set) var syncFailed = false
    var syncState: SyncState { syncFailed ? .error : ((sending || !outbox.isEmpty) ? .syncing : .synced) }

    // Diagnostics (shown in Settings)
    var lastSync = "—"
    var lastSyncAt: Date?          // timestamp of the last successful sync, shown in Statistics
    var selfTestResult = "not run"

    // Sync statistics for the cloud popover (this app session only, not persisted)
    let sessionStart = Date()
    var sentOps = 0                // ops the server acked
    var sentBatches = 0            // POST /ops requests that succeeded
    var failedSends = 0            // POST /ops requests that failed (retried later)
    var lastPullAt: Date?          // last successful full doc fetch
    var remoteUpdates = 0          // pushes from other devices picked up via SSE
    var lastRemoteAt: Date?
    var liveConnected = false      // the SSE stream is open
    var lastSyncError: String?
    var pendingOpCount: Int { outbox.count }
    var showSyncStats = false      // the toolbar cloud was tapped → stats sheet (ContentView)

    /// "Sync now" from the popover: flush the queue and refetch the doc.
    func syncNow() async {
        drain()
        if editingID == nil { await loadDoc() } else { pendingRemoteRefresh = true }
        if liveConnected == false { startEvents() }
    }

    /// End-to-end check of the op path through the app's own networking:
    /// insert → update → read back → delete. Tells us whether sends actually work.
    func syncSelfTest() async {
        guard let api, let graphID = activeGraph?.id, let root = doc?.root else {
            selfTestResult = "no active graph"; return
        }
        let id = clock.newID()
        do {
            let v1 = try await api.postOps(graphID: graphID, ops: [
                Op(kind: "insert", node: id, hlc: clock.stamp(), parent: root, ord: 0, data: ["text": .string("selftest")])
            ], device: clock.device)
            let v2 = try await api.postOps(graphID: graphID, ops: [
                Op(kind: "update", node: id, hlc: clock.stamp(), patch: ["text": .string("selftest-ok")])
            ], device: clock.device)
            let readback = try await api.doc(graphID: graphID).doc.nodes[id]?.text ?? "∅"
            _ = try await api.postOps(graphID: graphID, ops: [
                Op(kind: "delete", node: id, hlc: clock.stamp(), ts: Int(Date().timeIntervalSince1970 * 1000))
            ], device: clock.device)
            selfTestResult = "insert v\(v1) · update v\(v2) · readback=\(readback)"
        } catch {
            selfTestResult = "✗ \(error)"
        }
    }

    /// Queue ops and drain the outbox in strict FIFO order — one request at a time —
    /// so an `insert` is always acked before the `update` that fills its text.
    /// (Sent concurrently, a text update can reach the server before the node exists
    /// and get dropped, which is why structure synced but text didn't.)
    private func send(_ ops: [Op]) {
        // stamp the touched nodes' modified time locally (the server does the same) so
        // "last edited" in Pages updates immediately, not only after a reload
        let now = Date().timeIntervalSince1970 * 1000
        for op in ops where op.kind == "insert" || op.kind == "update" || op.kind == "move" {
            doc?.nodes[op.node]?.m = now
        }
        invalidateRefIndex()   // every doc mutation funnels through here
        persistDoc()           // …so this is where the offline snapshot stays current
        outbox.append(contentsOf: ops)
        persistOutbox()
        drain()
    }

    private func drain() {
        guard !sending, !outbox.isEmpty, let api, let graphID = activeGraph?.id else { return }
        sending = true
        let batch = outbox                       // keep it queued until it's acked
        let device = clock.device
        let dname = deviceName
        let kinds = batch.map(\.kind).joined(separator: ",")
        Task {
            do {
                version = try await api.postOps(graphID: graphID, ops: batch, device: device, deviceName: dname)
                outbox.removeFirst(batch.count)  // drop only the acked prefix (edits during await stay)
                persistOutbox()
                persistDoc()                     // acked edits now live only in the snapshot
                lastSync = "\(kinds) → v\(version)"
                lastSyncAt = Date()
                sentOps += batch.count
                sentBatches += 1
                lastSyncError = nil
                syncFailed = false
                isOffline = false
                sending = false
                drain()                          // flush anything queued during the await
            } catch {
                // offline / transient: keep the batch queued and retry later
                lastSync = "queued offline: \(kinds)"
                failedSends += 1
                lastSyncError = error.localizedDescription
                syncFailed = true
                isOffline = true
                sending = false
            }
        }
    }

    // MARK: - Live sync (SSE)

    private var eventTask: Task<Void, Never>?
    private var pendingRemoteRefresh = false

    private static let eventSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 3600
        config.httpCookieStorage = .shared
        return URLSession(configuration: config)
    }()

    /// Subscribe to the active graph's server-sent events; refetch when a change
    /// with a newer version arrives (from another device). Reconnects on drop.
    func startEvents() {
        eventTask?.cancel()
        guard let api, let graphID = activeGraph?.id else { return }
        let base = api.baseURL
        eventTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.consumeEvents(base: base, graphID: graphID)
                if Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: 2_000_000_000)  // reconnect backoff
            }
        }
    }

    func stopEvents() { eventTask?.cancel(); eventTask = nil }

    private func consumeEvents(base: URL, graphID: String) async {
        var request = URLRequest(url: base.appendingPathComponent("api/g/\(graphID)/events"))
        request.timeoutInterval = 3600
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await Self.eventSession.bytes(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { liveConnected = false; return }
            liveConnected = true
            defer { liveConnected = false }
            for try await line in bytes.lines {
                if Task.isCancelled { return }
                guard line.hasPrefix("data:") else { continue }  // ignore :hb heartbeats
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                guard let data = payload.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let remoteVersion = obj["version"] as? Int, remoteVersion > version else { continue }
                remoteUpdates += 1
                lastRemoteAt = Date()
                if editingID == nil {
                    await loadDoc()
                } else {
                    pendingRemoteRefresh = true   // don't disturb the caret; catch up on blur
                }
            }
        } catch { /* dropped → the loop reconnects */ }
    }

    private func adopt(user: RUser, graphs: [RGraph], api: RhizomeAPI) async {
        self.user = user
        self.graphs = graphs
        // hand the signed-in session to the Share Extension via the App Group
        AppGroup.mirrorSession(from: api.baseURL)
        AppGroup.setCaptureTimestamp(captureTimestamp)
        AppGroup.setCaptureBullet(captureBullet)
        if activeGraphID == nil || !graphs.contains(where: { $0.id == activeGraphID }) {
            activeGraphID = graphs.first?.id
        }
        phase = .ready
        loadOutbox()          // restore edits queued offline in a previous run
        await loadDoc()       // online → fetch + cache + drain; offline → cached doc
        startEvents()
    }

    // MARK: - Offline op queue (persisted per graph)

    private func outboxKey(_ graphID: String) -> String { "outbox-\(graphID).json" }

    // MARK: - Offline doc snapshot

    @ObservationIgnored private var docPersistTask: Task<Void, Never>?

    /// Snapshot the doc we are actually showing — the server's state *plus* everything typed
    /// since — so a cold offline start restores it.
    ///
    /// This used to cache the raw server response instead, and only at the moment of a
    /// successful fetch. Everything written afterwards lived in exactly two places: memory,
    /// and (until the server acked it) the outbox. An acked edit was dropped from the outbox
    /// but never made it into the cache, so relaunching the app without a network showed a doc
    /// from the last online fetch: the day's notes were gone, and `ensureToday` — finding no
    /// day for today in that stale doc — created a *second* journal day for the same date.
    /// (Observed on 2026-08-17 and 2026-08-19, both healed server-side afterwards.) The edits
    /// were never really lost, which is why they came back the moment the phone had signal
    /// again — but for hours the app said otherwise. The web client has always cached the live
    /// doc (`cacheDoc` in app.js); this brings iOS in line.
    ///
    /// Debounced by default: a full doc encode on every keystroke flush would be wasteful.
    /// `now: true` writes synchronously — used on load and when the app leaves the foreground,
    /// the two moments where the next thing that happens may be a cold start.
    func persistDoc(now: Bool = false) {
        guard let graphID = activeGraph?.id, doc != nil else { return }
        docPersistTask?.cancel()
        guard !now else { writeDocSnapshot(graphID); return }
        docPersistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.writeDocSnapshot(graphID)
        }
    }

    /// Writing `doc` under a graph id only makes sense while that graph is still the active one:
    /// switching graphs replaces `doc` wholesale, and a debounce that fired afterwards would
    /// stamp the new graph's document into the old graph's snapshot file — which the old graph
    /// would then boot from offline. Re-check at write time, not at schedule time.
    private func writeDocSnapshot(_ graphID: String) {
        guard let doc, activeGraph?.id == graphID else { return }
        LocalStore.save(RDocResponse(version: version, doc: doc), "doc-\(graphID).json")
    }

    private func persistOutbox() {
        guard let graphID = activeGraph?.id else { return }
        LocalStore.save(outbox, outboxKey(graphID))
    }

    private func loadOutbox() {
        guard let graphID = activeGraph?.id else { outbox = []; return }
        outbox = LocalStore.load([Op].self, outboxKey(graphID)) ?? []
    }

    /// Leaving the foreground is the last moment before a possible cold start (iOS kills
    /// backgrounded apps freely) — commit the open line and write the offline snapshot now
    /// rather than on the debounce.
    func onBackground() {
        flushCurrent()
        persistDoc(now: true)
        persistOutbox()
    }

    /// Retry pending sends + refresh when the app returns to the foreground.
    func onForeground() {
        guard user != nil else { return }
        startEvents()
        Task { await loadDoc() }   // loadDoc ensures today's day (catches a day rollover)
    }

    // MARK: - Network monitor (instant reconnect)

    private var netMonitor: NWPathMonitor?

    func startNetworkMonitor() {
        guard netMonitor == nil else { return }
        let monitor = NWPathMonitor()
        netMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self, self.user != nil else { return }
                if path.status == .satisfied, self.isOffline {
                    self.startEvents()          // resubscribe
                    await self.loadDoc()        // refresh + drain the offline queue
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "rhizome.net"))
    }
}

extension Data {
    /// base64url without padding (RFC 4648 §5), as PKCE and the server's codes use it.
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
