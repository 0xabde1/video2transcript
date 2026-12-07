import SwiftUI
import WebKit

// Navigateur intégré : l'utilisateur ouvre la page du cours, se connecte si
// besoin et lance la vidéo. Un script injecté relève les adresses de flux que
// le lecteur charge ; l'app choisit ensuite celle qui contient le son.
//
// Cela ne contourne aucune protection : seuls les flux que la page lit déjà en
// clair (HLS ou fichier direct, sans DRM) sont repérables et téléchargeables.

struct GrabResult {
    let url: String
    /// En-têtes HTTP (Referer, Cookie) à rejouer pour télécharger le flux,
    /// au format attendu par ffmpeg : une ligne par en-tête, terminée par CRLF.
    let headers: String
    let title: String
}

/// WKUserContentController retient fortement son gestionnaire de messages :
/// ce relais évite que le Grabber et sa WKWebView se retiennent mutuellement.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(c, didReceive: message)
    }
}

final class Grabber: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    enum Status { case loading, waiting, checking, noAudio, found }

    @Published var status: Status = .loading
    @Published var pageTitle = ""

    let webView: WKWebView
    var onFound: ((GrabResult) -> Void)?

    private var candidates: [String] = []
    private var rejected = Set<String>()
    private var debounce: DispatchWorkItem?
    private var resolving = false
    private var finished = false

    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"

    /// Relève les adresses de médias vues par la page : requêtes réseau
    /// (PerformanceObserver, XHR, fetch) et attributs des balises vidéo/audio.
    private static let script = """
    (function () {
      if (window.__grabInstalled) return;
      window.__grabInstalled = true;
      var seen = {};
      var re = /\\.(m3u8|mp4|m4a|mp3|m4v|mov|webm|aac|ogg|wav)(\\?|#|$)/i;
      function send(u) {
        try {
          if (!u || typeof u !== 'string') return;
          u = new URL(u, location.href).href;
          if (!/^https?:/.test(u) || seen[u] || !re.test(u)) return;
          seen[u] = 1;
          window.webkit.messageHandlers.grab.postMessage(u);
        } catch (e) {}
      }
      try {
        new PerformanceObserver(function (list) {
          list.getEntries().forEach(function (e) { send(e.name); });
        }).observe({ type: 'resource', buffered: true });
      } catch (e) {}
      var open = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function (method, url) {
        send(String(url));
        return open.apply(this, arguments);
      };
      var originalFetch = window.fetch;
      if (originalFetch) {
        window.fetch = function (input) {
          try { send(typeof input === 'string' ? input : (input && input.url)); } catch (e) {}
          return originalFetch.apply(this, arguments);
        };
      }
      setInterval(function () {
        var els = document.querySelectorAll('video, audio, source');
        for (var i = 0; i < els.length; i++) { send(els[i].currentSrc); send(els[i].src); }
      }, 1000);
    })();
    """

    init(pageURL: URL) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()   // la connexion est conservée d'une fois sur l'autre
        config.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        config.userContentController.addUserScript(
            WKUserScript(source: Grabber.script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        config.userContentController.add(WeakHandler(self), name: "grab")
        webView.customUserAgent = Grabber.userAgent
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.load(URLRequest(url: pageURL))
    }

    func stop() {
        finished = true
        debounce?.cancel()
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)   // coupe la lecture en cours
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageTitle = webView.title ?? ""
        if status == .loading { status = .waiting }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if status == .loading { status = .waiting }
    }

    /// Les liens qui demandent une nouvelle fenêtre s'ouvrent dans la même vue.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
        return nil
    }

    // MARK: Collecte

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !finished, let url = message.body as? String,
              !candidates.contains(url), !rejected.contains(url) else { return }
        candidates.append(url)
        if status == .waiting || status == .loading || status == .noAudio { status = .checking }
        // Le lecteur charge ses playlists en rafale : on attend qu'elles soient
        // toutes passées avant de choisir.
        debounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.resolve() }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func resolve() {
        guard !finished, !resolving else { return }
        resolving = true
        let pool = candidates.filter { !rejected.contains($0) }
        let referer = webView.url?.absoluteString ?? ""
        let title = webView.title ?? ""
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            DispatchQueue.global(qos: .userInitiated).async {
                let found = Grabber.pick(from: pool, cookies: cookies, referer: referer)
                DispatchQueue.main.async {
                    guard let self, !self.finished else { return }
                    self.resolving = false
                    if let (url, headers) = found {
                        self.finished = true
                        self.status = .found
                        UserDefaults.standard.set(url, forKey: "lastGrabbedURL")
                        let result = GrabResult(url: url, headers: headers, title: title)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                            self.stop()
                            self.onFound?(result)
                        }
                    } else {
                        pool.forEach { self.rejected.insert($0) }
                        self.status = .noAudio
                        // De nouvelles adresses ont pu arriver pendant la vérification.
                        if self.candidates.contains(where: { !self.rejected.contains($0) }) { self.resolve() }
                    }
                }
            }
        }
    }

    // MARK: Choix du flux qui contient le son

    private static func isPlaylist(_ url: String) -> Bool {
        url.lowercased().components(separatedBy: "?")[0].hasSuffix(".m3u8")
    }

    private static func headers(for url: String, cookies: [HTTPCookie], referer: String) -> String {
        var lines: [String] = []
        if !referer.isEmpty { lines.append("Referer: \(referer)") }
        if let host = URL(string: url)?.host {
            let matching = cookies.filter { cookie in
                let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
                return host == domain || host.hasSuffix("." + domain)
            }
            if !matching.isEmpty {
                lines.append("Cookie: " + matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; "))
            }
        }
        return lines.map { $0 + "\r\n" }.joined()
    }

    private static func fetchText(_ url: String, headers: String) -> String? {
        guard let u = URL(string: url) else { return nil }
        var request = URLRequest(url: u, timeoutInterval: 10)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for line in headers.components(separatedBy: "\r\n") where !line.isEmpty {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 { request.setValue(parts[1], forHTTPHeaderField: parts[0]) }
        }
        let semaphore = DispatchSemaphore(value: 0)
        var text: String?
        URLSession.shared.dataTask(with: request) { data, _, _ in
            if let data, data.count < 2_000_000 { text = String(data: data, encoding: .utf8) }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 12)
        return text
    }

    private static func attribute(_ name: String, in line: String) -> String? {
        guard let r = line.range(of: name + "=") else { return nil }
        let rest = line[r.upperBound...]
        if rest.hasPrefix("\"") {
            let body = rest.dropFirst()
            return body.firstIndex(of: "\"").map { String(body[..<$0]) }
        }
        return String(rest.prefix { $0 != "," })
    }

    /// Classe les adresses de la plus prometteuse à la moins prometteuse, puis
    /// garde la première dont ffmpeg confirme qu'elle contient une piste son.
    static func pick(from pool: [String], cookies: [HTTPCookie], referer: String) -> (String, String)? {
        let playlists = pool.filter(isPlaylist)
        // Dès qu'il y a du HLS, les .mp4 vus sont des segments, pas le cours entier.
        let base = playlists.isEmpty ? pool : playlists
        var ranked: [(rank: Int, url: String)] = []

        for url in base {
            let hdr = headers(for: url, cookies: cookies, referer: referer)
            guard isPlaylist(url) else {
                let audioOnly = [".mp3", ".m4a", ".aac", ".ogg", ".wav"].contains { url.lowercased().contains($0) }
                ranked.append((audioOnly ? 3 : 4, url))
                continue
            }
            let name = (URL(string: url)?.lastPathComponent ?? url).lowercased()
            guard let text = fetchText(url, headers: hdr), text.contains("#EXT-X-STREAM-INF") else {
                // Playlist de média : son nom est le seul indice avant vérification.
                ranked.append((name.contains("audio") ? 0 : 3, url))
                continue
            }
            // Playlist maîtresse : elle dit elle-même où est le son.
            let lines = text.components(separatedBy: .newlines)
            var audioURIs: [(isDefault: Bool, url: String)] = []
            var variants: [(bandwidth: Int, url: String)] = []
            for (i, line) in lines.enumerated() {
                if line.hasPrefix("#EXT-X-MEDIA"), line.contains("TYPE=AUDIO"),
                   let uri = attribute("URI", in: line), let abs = URL(string: uri, relativeTo: URL(string: url))?.absoluteString {
                    audioURIs.append((line.contains("DEFAULT=YES"), abs))
                }
                if line.hasPrefix("#EXT-X-STREAM-INF") {
                    let bandwidth = Int(attribute("BANDWIDTH", in: line) ?? "") ?? Int.max
                    if let next = lines[(i + 1)...].first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
                       let abs = URL(string: next.trimmingCharacters(in: .whitespaces), relativeTo: URL(string: url))?.absoluteString {
                        variants.append((bandwidth, abs))
                    }
                }
            }
            for a in audioURIs.sorted(by: { $0.isDefault && !$1.isDefault }) { ranked.append((0, a.url)) }
            // Sans piste séparée, le son est mêlé à l'image : la variante la plus
            // légère suffit et se télécharge plus vite.
            if let lightest = variants.min(by: { $0.bandwidth < $1.bandwidth }) { ranked.append((1, lightest.url)) }
            ranked.append((2, url))
        }

        var tried = Set<String>()
        for item in ranked.sorted(by: { $0.rank < $1.rank }).prefix(8) where tried.insert(item.url).inserted {
            let hdr = headers(for: item.url, cookies: cookies, referer: referer)
            if hasAudio(item.url, headers: hdr) { return (item.url, hdr) }
        }
        return nil
    }

    /// ffprobe n'est pas livré avec l'app : ffmpeg sans fichier de sortie
    /// décrit les pistes de l'entrée, puis s'arrête.
    private static func hasAudio(_ url: String, headers: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        var args = ["ffmpeg", "-nostdin", "-hide_banner"]
        if !headers.isEmpty { args += ["-headers", headers] }
        args += ["-i", url]
        p.arguments = args
        p.environment = Runner.environment
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return false }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 25, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return String(decoding: data, as: UTF8.self).contains(": Audio:")
    }
}

// MARK: - Vue

private struct WebView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct GrabberSheet: View {
    @StateObject private var grabber: Grabber
    let onFound: (GrabResult) -> Void
    let onCancel: () -> Void

    init(pageURL: URL, onFound: @escaping (GrabResult) -> Void, onCancel: @escaping () -> Void) {
        _grabber = StateObject(wrappedValue: Grabber(pageURL: pageURL))
        self.onFound = onFound
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Page du cours").fontWeight(.semibold)
                    Text(grabber.pageTitle.isEmpty ? "Chargement…" : grabber.pageTitle)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button { grabber.webView.goBack() } label: { Image(systemName: "chevron.left") }
                    .help("Page précédente")
                Button { grabber.webView.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Recharger la page")
                Button("Annuler") { grabber.stop(); onCancel() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)

            Divider()
            WebView(webView: grabber.webView)
            Divider()

            HStack(alignment: .center, spacing: 12) {
                statusIcon.frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusTitle).fontWeight(.semibold)
                    Text(statusHelp).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(statusColor.opacity(0.10))
        }
        .frame(width: 960, height: 680)
        .onAppear { grabber.onFound = onFound }
    }

    @ViewBuilder private var statusIcon: some View {
        switch grabber.status {
        case .loading, .checking: ProgressView().controlSize(.small)
        case .waiting: Image(systemName: "play.circle").font(.title2).foregroundStyle(Color.brand)
        case .noAudio: Image(systemName: "speaker.slash").font(.title3).foregroundStyle(.orange)
        case .found: Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green)
        }
    }

    private var statusColor: Color {
        switch grabber.status {
        case .found: return .green
        case .noAudio: return .orange
        default: return .brand
        }
    }

    private var statusTitle: String {
        switch grabber.status {
        case .loading: return "Chargement de la page…"
        case .waiting: return "Lancez la lecture de la vidéo"
        case .checking: return "Vidéo repérée — recherche de la piste son…"
        case .noAudio: return "Vidéo repérée, mais pas encore de son"
        case .found: return "Son trouvé — la transcription démarre"
        }
    }

    private var statusHelp: String {
        switch grabber.status {
        case .loading: return "Patientez un instant."
        case .waiting: return "Connectez-vous si la page le demande, ouvrez le cours puis appuyez sur lecture. Il n'y a rien d'autre à faire : le son est repéré automatiquement et cette fenêtre se ferme."
        case .checking: return "Quelques secondes : l'app vérifie quel flux contient le son."
        case .noAudio: return "Laissez la vidéo tourner quelques secondes, ou relancez la lecture."
        case .found: return "Cette fenêtre va se fermer."
        }
    }
}
