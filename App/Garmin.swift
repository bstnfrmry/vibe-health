import SwiftUI
import WebKit

/// Reads Garmin Connect from its own website, where you sign in. The password and the session stay in that web page.
/// Unofficial: it can break when Garmin changes its site.
@MainActor
final class Garmin: NSObject, ObservableObject, WKNavigationDelegate, WKScriptMessageHandler {
    static let shared = Garmin()
    struct Problem: LocalizedError { let errorDescription: String? }

    @Published private(set) var connected = UserDefaults.standard.bool(forKey: "garmin")
    @Published var signingIn = false
    @Published private(set) var status = ""
    private var ready = false
    /// How Garmin answered to the ways of asking. Names of headers only.
    private(set) var session = ""

    #if targetEnvironment(simulator)
    private static let site = ProcessInfo.processInfo.environment["TEST_GARMIN"].flatMap(URL.init) ?? URL(string: "https://connect.garmin.com")!
    #else
    private static let site = URL(string: "https://connect.garmin.com")!
    #endif

    /// Garmin's page signs its requests with headers of its own. This notes each kind it sees, so ours can do the same. They stay in the page.
    private static let watcher = """
    (() => {
      const note = (url, headers) => {
        const u = new URL(url, location.href), m = u.pathname.match(/^(.*?)\\/[a-z]+-service\\//);
        if (u.origin !== location.origin || !m) return;
        const keep = {};
        new Headers(headers || {}).forEach((v, k) => { if (!/^(content-|accept)/.test(k)) keep[k] = v; });
        const all = window.__vibes = window.__vibes || [], same = m[1] + ' ' + Object.keys(keep).sort();
        const old = all.find(c => c.same === same);
        if (old) { old.headers = keep; return; }
        all.push({ same, base: m[1], headers: keep });
        window.webkit.messageHandlers.vibe.postMessage('ready');
      };
      const get = window.fetch;
      window.fetch = async function (input, init) {
        const r = await get.apply(this, arguments);
        try { if (r.ok) note(input.url || String(input), (init && init.headers) || input.headers); } catch {}
        return r;
      };
      const X = XMLHttpRequest.prototype, open = X.open, set = X.setRequestHeader;
      X.open = function (method, url) {
        this.__url = String(url); this.__headers = {};
        this.addEventListener('load', () => { try { if (this.status >= 200 && this.status < 300) note(this.__url, this.__headers); } catch {} });
        return open.apply(this, arguments);
      };
      X.setRequestHeader = function (k, v) { this.__headers[k] = v; return set.apply(this, arguments); };
    })();
    """

    private(set) lazy var web: WKWebView = {
        let c = WKWebViewConfiguration()
        // As on a computer: on a phone, Garmin may send you to its app instead.
        c.defaultWebpagePreferences.preferredContentMode = .desktop
        c.applicationNameForUserAgent = "Version/18.6 Safari/605.1.15"
        c.userContentController.addUserScript(WKUserScript(source: Garmin.watcher, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        c.userContentController.add(self, name: "vibe")
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 1200, height: 900), configuration: c)
        w.navigationDelegate = self
        return w
    }()

    func connect() {
        ready = false; status = ""; signingIn = true
        load()
    }

    func disconnect() async {
        web.stopLoading()
        let store = web.configuration.websiteDataStore
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        ready = false; connected = false; status = ""
        // Another account starts from the beginning.
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key == "garmin" || key.hasPrefix("garmin.") {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func load() { web.load(URLRequest(url: Garmin.site.appending(path: "app/"))) }

    func webView(_: WKWebView, didStartProvisionalNavigation _: WKNavigation!) { ready = false }

    func userContentController(_: WKUserContentController, didReceive m: WKScriptMessage) {
        guard m.frameInfo.isMainFrame, m.frameInfo.securityOrigin.host == Garmin.site.host() else { return }
        ready = true
        guard signingIn else { return }
        signingIn = false; connected = true
        UserDefaults.standard.set(true, forKey: "garmin")
        Task { await Syncer.shared.sync() }
    }

    private func open() async throws {
        if ready, try await choose() == nil { return }
        load()
        var refused: String?
        for i in 0..<80 {
            try await Task.sleep(for: .milliseconds(500))
            // The page's first requests may not carry everything Garmin wants, so later ones get a try too.
            if ready, i % 4 == 0 { refused = try await choose(); if refused == nil { return } }
        }
        if let refused { throw Problem(errorDescription: "Garmin refused. (\(refused))") }
        // The address tells whether it's the sign-in page or a change in their site. Its parameters may hold tokens, so they're left out.
        let at = web.url.map { ($0.host() ?? "") + $0.path() } ?? "nowhere"
        throw Problem(errorDescription: at.contains("sign") || at.contains("sso")
            ? "Garmin: sign in again." : "Garmin: the site didn't answer as expected. (\(at))")
    }

    /// Settles on headers that Garmin accepts. If none do, returns what it answered to each, by the names of the headers.
    private func choose() async throws -> String? {
        let out = try await web.callAsyncJavaScript("""
            const all = [...(window.__vibes || [])].reverse(), tag = document.querySelector('meta[name="csrf-token"], meta[name="_csrf"]');
            // Garmin's page keeps its token in a tag. Without it, most addresses refuse.
            if (tag && tag.content) all.unshift({ same: 'tag', base: '/gc-api', headers: { 'connect-csrf-token': tag.content } });
            const said = [];
            for (const c of all) {
              let good = true, line = c.same + ':';
              for (const path of ['/activitylist-service/activities/search/activities?start=0&limit=1', '/userprofile-service/userprofile/userProfileBase']) {
                const r = await fetch(c.base + path, { headers: { ...c.headers, accept: 'application/json' }, credentials: 'include' });
                line += ' ' + r.status; good = good && r.ok;
                if (!r.ok) line += ' ' + (await r.text()).replace(/<[^>]*>/g, ' ').replace(/\\s+/g, ' ').slice(0, 80);
              }
              said.push(line);
              if (good) { window.__vibe = c; return { ok: true, said: said.join('; ') }; }
            }
            return { ok: false, said: said.join('; ') || 'nothing seen' };
            """, contentWorld: .page) as? [String: Any]
        session = out?["said"] as? String ?? "no answer"
        return out?["ok"] as? Bool == true ? nil : session
    }

    /// Runs inside Garmin's page, so it goes out like the page's own requests. Nil when Garmin has nothing there.
    func get(_ path: String) async throws -> Any? {
        try Task.checkCancellation()
        // Unhurried, so Garmin doesn't take it for an attack.
        try await Task.sleep(for: .milliseconds(60))
        let out = try await web.callAsyncJavaScript("""
            const r = await fetch(window.__vibe.base + path, { headers: { ...window.__vibe.headers, accept: 'application/json' }, credentials: 'include' });
            return { status: r.status, body: r.ok ? await r.text() : '' };
            """, arguments: ["path": path], contentWorld: .page) as? [String: Any]
        let code = out?["status"] as? Int ?? 0, body = out?["body"] as? String ?? ""
        switch code {
        case 200 where !body.isEmpty: return try JSONSerialization.jsonObject(with: Data(body.utf8), options: .fragmentsAllowed)
        case 200, 204: return nil
        case 401: ready = false; throw Problem(errorDescription: "Garmin: sign in again.")
        case 429: throw Problem(errorDescription: "Garmin asked to slow down. The rest will come with a later sync.")
        default: throw Refused(code: code, path: String(path.prefix { $0 != "?" }))
        }
    }
    /// One source said no. The others may still work.
    struct Refused: LocalizedError {
        let code: Int, path: String
        var errorDescription: String? { "Garmin answered with error \(code) for \(path.split(separator: "/").prefix(3).joined(separator: "/"))." }
    }

    func sync(to mac: Mac, _ database: String) async throws {
        do {
            try await open()
            let left = try await GarminSync(garmin: self, mac: mac, database: database).run()
            status = left ? "More details with the next sync" : "Up to date"
        } catch { status = error.localizedDescription; throw error }
    }
    func show(_ text: String) { status = text }
}

/// Garmin's own sign-in page.
struct GarminSignIn: View {
    @ObservedObject var garmin: Garmin

    var body: some View {
        NavigationStack {
            Page(web: garmin.web)
                .navigationTitle("Garmin Connect").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { garmin.signingIn = false } } }
        }
    }

    private struct Page: UIViewRepresentable {
        let web: WKWebView
        func makeUIView(context _: Context) -> WKWebView { web }
        func updateUIView(_: WKWebView, context _: Context) {}
    }
}
