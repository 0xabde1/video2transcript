import SwiftUI
import AppKit
import UniformTypeIdentifiers

// Interface graphique de transcription. L'app n'implémente aucune étape
// elle-même : elle lance le script `video2transcript --transcript-only` embarqué dans
// ses ressources et traduit sa sortie texte en étapes, progression et résultat.
// Chaque lancement repart de zéro (`--force`) : l'audio est toujours transcrit
// en entier, il n'y a pas de reprise.

// MARK: - Thème

extension Color {
    /// Bordeaux en clair, corail en sombre : même teinte, lisible sur les deux fonds.
    static let brand = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.91, green: 0.50, blue: 0.44, alpha: 1)
            : NSColor(red: 0.48, green: 0.18, blue: 0.18, alpha: 1)
    })
    static let card = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.055)
            : NSColor(white: 0, alpha: 0.035)
    })
    static let hairline = Color(nsColor: .separatorColor)
}

struct Card<Content: View>: View {
    var padding: CGFloat = 18
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.hairline.opacity(0.6)))
    }
}

struct Bar: View {
    var value: Double
    var height: CGFloat = 10
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10))
                Capsule()
                    .fill(LinearGradient(colors: [Color.brand.opacity(0.75), Color.brand], startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(height, geo.size.width * min(1, max(0, value))))
            }
        }
        .frame(height: height)
        .animation(.easeInOut(duration: 0.8), value: value)
    }
}

// MARK: - Modèle

/// Modèles Whisper proposés, les mêmes que dans l'application Windows.
struct Precision: Identifiable {
    let key: String
    let label: String
    let size: String
    var id: String { key }

    static let all = [
        Precision(key: "large-v3-turbo", label: "Meilleure — recommandé (modèle de 1,6 Go)", size: "1,6 Go"),
        Precision(key: "small", label: "Rapide — pour un Mac Intel (modèle de 470 Mo)", size: "470 Mo"),
        Precision(key: "tiny", label: "Brouillon — très rapide, peu fiable (75 Mo)", size: "75 Mo"),
    ]

    /// Sur Apple Silicon, Whisper calcule sur la puce graphique ; sur Intel, sur
    /// le processeur seul, bien plus lentement : le réglage par défaut en tient compte.
    static var isIntel: Bool {
        #if arch(x86_64)
        return true
        #else
        return false
        #endif
    }

    static var recommended: Precision { isIntel ? all[1] : all[0] }
    static func find(_ key: String) -> Precision { all.first { $0.key == key } ?? recommended }
}

enum StepState { case pending, running, done, failed }
enum Phase { case idle, running, success, failure }

struct Step: Identifiable {
    let id: Int
    let title: String
    let symbol: String
    /// Ce que l'étape fait, dit simplement, affiché pendant qu'elle tourne.
    let explanation: String
    let weight: Double
    var state: StepState = .pending
    var detail: String = ""
    var fraction: Double? = nil
    var startedAt: Date? = nil
}

final class Runner: ObservableObject {
    @Published var steps: [Step] = Runner.freshSteps()
    @Published var phase: Phase = .idle
    @Published var progress: Double = 0
    @Published var now = Date()
    @Published var log = ""
    @Published var errorMessage: String?
    @Published var resultURL: URL?
    @Published var missingDeps: String?
    /// Durée totale de l'audio, connue dès que la source l'annonce.
    @Published var audioTotal: Double?
    /// Durée d'audio déjà traitée par l'étape en cours.
    @Published var audioDone: Double = 0
    @Published var wordCount: Int?

    private(set) var startedAt = Date()
    private(set) var finishedAt: Date?
    private var process: Process?
    private var buffer = Data()
    private var current: Int?
    private var cancelled = false
    private var collectingError = false
    private var timer: Timer?
    /// Vrai pendant le téléchargement du modèle (première utilisation) : la
    /// petite barre de l'étape montre le téléchargement, la barre générale attend.
    private var downloadingModel = false
    private var modelSize = "1,6 Go"
    /// Vrai quand le son vient de YouTube : le téléchargement par yt-dlp occupe
    /// l'essentiel de la première étape, la conversion par ffmpeg le reste.
    private var fromYouTube = false
    private static let youTubeShare = 0.9

    static func freshSteps() -> [Step] {
        [
            Step(id: 1, title: "Récupération du son", symbol: "waveform",
                 explanation: "Le son du cours est téléchargé (ou extrait du fichier) et préparé pour la transcription. L'image n'est pas récupérée : seul le son sert.",
                 weight: 0.15),
            Step(id: 2, title: "Transcription", symbol: "text.bubble",
                 explanation: "Whisper écoute l'enregistrement du début à la fin et le met par écrit, directement sur ce Mac : rien n'est envoyé sur internet. C'est l'étape la plus longue, quelques minutes par heure de cours sur un Mac récent.",
                 weight: 0.85),
        ]
    }

    static var scriptPath: String? { Bundle.main.path(forResource: "video2transcript", ofType: nil) }
    /// ffmpeg, whisper-cli, yt-dlp et qjs, livrés dans l'application.
    static var toolsPath: String? { Bundle.main.path(forResource: "tools", ofType: nil) }

    /// Quand l'utilisateur ouvre l'app via « Ouvrir quand même » plutôt qu'avec
    /// `xattr`, les outils embarqués gardent l'attribut de quarantaine et macOS
    /// refuserait de les lancer. On le retire, s'il est possible d'écrire dans
    /// l'application (ce qui est le cas une fois glissée dans Applications).
    static func clearToolsQuarantine() {
        guard let tools = toolsPath else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        p.arguments = ["-dr", "com.apple.quarantine", tools]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }

    /// Une app lancée depuis le Finder n'hérite ni du PATH du shell ni d'une
    /// locale UTF-8 : on fournit les deux au script.
    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let extra = (toolsPath.map { [$0] } ?? []) + ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        env["PATH"] = (extra + existing.filter { !extra.contains($0) }).joined(separator: ":")
        env["LC_ALL"] = "en_US.UTF-8"
        env["LANG"] = "en_US.UTF-8"
        return env
    }

    var currentStep: Step? { current.flatMap { steps.indices.contains($0) ? steps[$0] : nil } }
    var elapsed: TimeInterval { (finishedAt ?? now).timeIntervalSince(startedAt) }

    /// Temps restant de l'étape en cours, calculé sur la vitesse réellement mesurée.
    var remainingInStep: TimeInterval? {
        guard let s = currentStep, s.state == .running,
              let f = s.fraction, f > 0.04, f < 1, let t0 = s.startedAt else { return nil }
        let spent = now.timeIntervalSince(t0)
        guard spent > 8 else { return nil }
        return spent * (1 - f) / f
    }

    // MARK: Vérification des composants

    func checkDependencies() {
        guard let script = Runner.scriptPath else {
            missingDeps = "Le script de transcription est absent de l'application."
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            Runner.clearToolsQuarantine()
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [script, "--doctor"]
            p.environment = Runner.environment
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            var out = ""
            do {
                try p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                out = String(decoding: data, as: UTF8.self)
            } catch {
                out = error.localizedDescription
            }
            // Claude et le navigateur ne servent qu'à la rédaction en PDF,
            // que cette app ne fait pas : leur absence n'est pas bloquante.
            let missing = out.split(separator: "\n")
                .filter { $0.contains("manque") && !$0.contains("Claude") && !$0.contains("navigateur") }
                .map { line -> String in
                    // « manque ffmpeg » suivi de l'aide sur la ligne d'après : seul le nom compte.
                    let name = line.replacingOccurrences(of: "manque", with: "")
                    return name.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespaces)
                }
            DispatchQueue.main.async {
                self.missingDeps = missing.isEmpty ? nil : missing.joined(separator: "\n")
            }
        }
    }

    func openDownloadPage() {
        if let url = URL(string: "https://github.com/0xabde1/video2transcript/releases/latest") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Exécution

    func start(source: String, lang: String, model: String, outDir: String, headers: String = "", name: String? = nil) {
        guard phase != .running, let script = Runner.scriptPath else { return }
        steps = Runner.freshSteps()
        log = ""
        errorMessage = nil
        resultURL = nil
        buffer = Data()
        current = nil
        cancelled = false
        collectingError = false
        fromYouTube = false
        audioTotal = nil
        audioDone = 0
        wordCount = nil
        progress = 0
        startedAt = Date()
        finishedAt = nil
        now = Date()

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        var args = [script, "--transcript-only", "--txt-only", "--force", "--no-open",
                    "-l", lang, "--model", model, "-o", outDir]
        modelSize = Precision.find(model).size
        if let name, !name.isEmpty { args += ["-n", name] }
        p.arguments = args + ["--", source]
        var env = Runner.environment
        if !headers.isEmpty { env["V2T_HTTP_HEADERS"] = headers }
        p.environment = env
        p.currentDirectoryURL = URL(fileURLWithPath: outDir)
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            DispatchQueue.main.async { self?.consume(data) }
        }
        p.terminationHandler = { [weak self] proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            let rest = pipe.fileHandleForReading.readDataToEndOfFile()
            DispatchQueue.main.async {
                guard let self else { return }
                self.consume(rest + Data([10]))
                self.finish(status: proc.terminationStatus)
            }
        }

        do {
            try p.run()
            process = p
            phase = .running
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        } catch {
            errorMessage = "Lancement impossible : \(error.localizedDescription)"
            phase = .failure
        }
    }

    func cancel() {
        guard let p = process, p.isRunning else { return }
        cancelled = true
        // ffmpeg et whisper sont des enfants directs du script.
        let killer = Process()
        killer.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        killer.arguments = ["-TERM", "-P", String(p.processIdentifier)]
        try? killer.run()
        killer.waitUntilExit()
        p.terminate()
    }

    func reset() {
        guard phase != .running else { return }
        phase = .idle
        errorMessage = nil
        resultURL = nil
    }

    private func finish(status: Int32) {
        timer?.invalidate()
        timer = nil
        process = nil
        finishedAt = Date()
        if status == 0, resultURL != nil {
            for i in steps.indices { steps[i].state = .done; steps[i].fraction = nil }
            if let total = audioTotal { audioDone = total }
            progress = 1
            phase = .success
            NSSound(named: "Glass")?.play()
        } else {
            for i in steps.indices where steps[i].state == .running {
                steps[i].state = .failed
                steps[i].fraction = nil
            }
            if cancelled {
                errorMessage = "Transcription arrêtée à votre demande. Aucun fichier n'a été écrit."
            } else if errorMessage == nil {
                errorMessage = "Le traitement s'est arrêté de façon inattendue (code \(status)). Le journal donne le détail."
            }
            phase = .failure
            if !cancelled { NSSound(named: "Basso")?.play() }
        }
        NSApp.requestUserAttention(.informationalRequest)
    }

    // MARK: Progression

    private func tick() {
        now = Date()
        // Source dont la durée est inconnue : la barre du téléchargement avance
        // sans jamais prétendre être finie.
        if let c = current, steps[c].id == 1, steps[c].state == .running, audioTotal == nil, !fromYouTube,
           let t0 = steps[c].startedAt {
            steps[c].fraction = 0.9 * (1 - exp(-now.timeIntervalSince(t0) / 60))
            recompute()
        }
    }

    private func recompute() {
        var done = 0.0
        for s in steps {
            switch s.state {
            case .done: done += s.weight
            case .running: done += (downloadingModel && s.id == 2) ? 0 : s.weight * (s.fraction ?? 0)
            default: break
            }
        }
        // La barre ne recule jamais.
        progress = max(progress, min(0.99, done))
    }

    /// Découpe le flux en lignes ; `\r` compte comme fin de ligne car ffmpeg et
    /// le script réécrivent leur ligne de progression sur place.
    private func consume(_ data: Data) {
        buffer.append(data)
        while let idx = buffer.firstIndex(where: { $0 == 10 || $0 == 13 }) {
            let lineData = buffer[buffer.startIndex..<idx]
            buffer.removeSubrange(buffer.startIndex...idx)
            let line = String(decoding: lineData, as: UTF8.self)
            if !line.trimmingCharacters(in: .whitespaces).isEmpty { handle(line) }
        }
        recompute()
    }

    private func handle(_ raw: String) {
        let line = raw.trimmingCharacters(in: .whitespaces)

        // En-tête d'étape : « [2/4] Transcription (Whisper, en local) »
        if line.count > 5, line.hasPrefix("["), let n = Int(String(line[line.index(after: line.startIndex)])),
           line.dropFirst(2).hasPrefix("/4]") {
            appendLog(line)
            if let c = current, steps[c].state == .running { steps[c].state = .done; steps[c].fraction = nil }
            let i = n - 1
            guard steps.indices.contains(i) else { return }
            current = i
            steps[i].state = .running
            steps[i].startedAt = Date()
            steps[i].detail = i == 0 ? "Analyse de la source…" : "Chargement du modèle de reconnaissance vocale…"
            audioDone = 0
            return
        }

        if line.hasPrefix("Erreur :") {
            appendLog(line)
            errorMessage = String(line.dropFirst("Erreur :".count)).trimmingCharacters(in: .whitespaces)
            collectingError = true
            return
        }
        if collectingError {
            appendLog(line)
            errorMessage = (errorMessage ?? "") + " " + line
            return
        }

        if line.hasPrefix("Terminé.") {
            appendLog(line)
            let rest = line.dropFirst("Terminé.".count).trimmingCharacters(in: .whitespaces)
            if rest.hasPrefix("/") { resultURL = URL(fileURLWithPath: rest) }
            return
        }

        guard let c = current else { appendLog(line); return }

        // Progression ffmpeg : « size=… time=00:12:00.00 bitrate=… »
        if line.hasPrefix("size="), let r = line.range(of: "time=") {
            if let t = Runner.seconds(String(line[r.upperBound...].prefix(8))) {
                audioDone = t
                if let total = audioTotal, total > 0 {
                    let f = min(1, t / total)
                    steps[c].fraction = fromYouTube ? Runner.youTubeShare + (1 - Runner.youTubeShare) * f : f
                    steps[c].detail = "\(Runner.hms(t)) de son récupérées sur \(Runner.hms(total))"
                } else {
                    steps[c].detail = "\(Runner.hms(t)) de son récupérées"
                }
            }
            return
        }
        // Téléchargement depuis YouTube : « vidéo : 42 % »
        if line.hasPrefix("vidéo :") {
            fromYouTube = true
            let numbers = line.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap { Int($0) }
            if let percent = numbers.first {
                let f = min(1, Double(percent) / 100)
                steps[c].fraction = f * Runner.youTubeShare
                if let total = audioTotal { audioDone = f * total }
                steps[c].detail = "Téléchargement depuis YouTube : \(percent) %"
            }
            return
        }
        // Téléchargement du modèle : « modèle : 650 / 1549 Mo »
        if line.hasPrefix("modèle :") {
            downloadingModel = true
            let numbers = line.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap { Int($0) }
            if numbers.count >= 2, numbers[1] > 0 {
                steps[c].fraction = min(1, Double(numbers[0]) / Double(numbers[1]))
                steps[c].detail = "Première utilisation : téléchargement du modèle, \(numbers[0]) Mo sur \(numbers[1]) Mo"
            } else if let first = numbers.first {
                steps[c].detail = "Première utilisation : téléchargement du modèle, \(first) Mo"
            }
            return
        }
        // Progression Whisper : « 00:05:10 / 2:09:45 »
        let parts = line.components(separatedBy: " / ")
        if parts.count == 2, let a = Runner.seconds(parts[0]), let b = Runner.seconds(parts[1]), b > 0 {
            if downloadingModel {
                // Le temps restant se calcule sur la transcription seule.
                downloadingModel = false
                steps[c].startedAt = Date()
            }
            audioTotal = b
            audioDone = a
            steps[c].fraction = min(1, a / b)
            steps[c].detail = "\(Runner.hms(a)) d'audio transcrites sur \(Runner.hms(b))"
            return
        }

        appendLog(line)

        if line.hasPrefix("durée :"), let t = Runner.seconds(String(line.dropFirst("durée :".count))) {
            audioTotal = t
            steps[c].detail = "Enregistrement de \(Runner.hms(t)) — récupération du son…"
        } else if line.hasPrefix("audio :"), let t = Runner.seconds(String(line.dropFirst("audio :".count))) {
            audioTotal = t
            audioDone = t
            steps[c].detail = "\(Runner.hms(t)) de son récupérées"
        } else if line.hasPrefix("connexion à YouTube") {
            fromYouTube = true
            steps[c].detail = "Connexion à YouTube…"
        } else if line.hasPrefix("mise à jour du composant YouTube") {
            steps[c].detail = "Mise à jour du composant YouTube…"
        } else if line.hasPrefix("première utilisation") {
            downloadingModel = true
            steps[c].detail = "Première utilisation : téléchargement du modèle de reconnaissance vocale (\(modelSize))…"
        } else if let w = Runner.int(in: line, before: " mots") {
            wordCount = w
            steps[c].detail = "\(Runner.grouped(w)) mots transcrits"
        }
    }

    private func appendLog(_ line: String) { log += line + "\n" }

    // MARK: Outils

    static func seconds(_ s: String) -> Double? {
        let p = s.trimmingCharacters(in: .whitespaces).split(separator: ":").compactMap { Double($0) }
        guard p.count == 3 else { return nil }
        return p[0] * 3600 + p[1] * 60 + p[2]
    }

    /// Durée d'audio, toujours au format h:mm:ss — 7785 -> « 2:09:45 ».
    static func hms(_ t: Double) -> String {
        let s = max(0, Int(t.rounded()))
        return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }

    /// Temps d'attente en clair — 192 -> « 3 min 12 s ».
    static func duration(_ t: TimeInterval) -> String {
        let s = max(0, Int(t.rounded()))
        if s >= 3600 { return "\(s / 3600) h \(String(format: "%02d", (s % 3600) / 60)) min" }
        if s >= 60 { return "\(s / 60) min \(String(format: "%02d", s % 60)) s" }
        return "\(s) s"
    }

    static func grouped(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "fr_FR")
        return f.string(from: NSNumber(value: n)) ?? String(n)
    }

    /// Entier placé juste avant `suffix` dans `line`.
    static func int(in line: String, before suffix: String) -> Int? {
        guard let r = line.range(of: suffix) else { return nil }
        let digits = line[..<r.lowerBound].reversed().prefix { $0.isNumber }
        return Int(String(digits.reversed()))
    }
}

// MARK: - YouTube

enum YouTube {
    /// Vrai pour l'adresse d'une vidéo YouTube (pas pour l'accueil ou une chaîne) :
    /// le script la confie à yt-dlp au lieu d'ouvrir la page.
    static func isVideo(_ address: String) -> Bool {
        guard let parts = URLComponents(string: address),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host?.lowercased() else { return false }
        let path = parts.path
        if host == "youtu.be" || host == "www.youtu.be" { return path.count > 1 }
        guard host == "youtube.com" || host.hasSuffix(".youtube.com")
                || host == "youtube-nocookie.com" || host.hasSuffix(".youtube-nocookie.com") else { return false }
        return path == "/watch" || path.hasPrefix("/shorts/") || path.hasPrefix("/live/") || path.hasPrefix("/embed/")
    }
}

// MARK: - Vue principale

struct ContentView: View {
    @StateObject private var runner = Runner()
    @StateObject private var updater = Updater()
    @State private var source = ""
    @AppStorage("lang") private var lang = "fr"
    @AppStorage("model") private var model = Precision.recommended.key
    @AppStorage("outDir") private var outDir = (NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first ?? NSHomeDirectory()) + "/Transcriptions"
    @State private var dropTargeted = false
    @State private var showLog = false
    @State private var confirmCancel = false
    @State private var copied = false

    @State private var showGrabber = false

    private enum SourceKind { case empty, page, youtube, stream, media, text, missing }

    private static let mediaExtensions: Set<String> = ["m3u8", "mp4", "m4a", "mp3", "m4v", "mov", "webm", "aac", "ogg", "wav", "mkv", "flac"]

    private var cleanSource: String { source.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var sourceKind: SourceKind {
        let s = cleanSource
        if s.isEmpty { return .empty }
        if s.hasPrefix("http://") || s.hasPrefix("https://") {
            // Un lien qui ne pointe pas sur un fichier média est une page web :
            // elle s'ouvre dans l'app, qui y repère le son.
            guard let url = URL(string: s) else { return .missing }
            if YouTube.isVideo(s) { return .youtube }
            return ContentView.mediaExtensions.contains(url.pathExtension.lowercased()) ? .stream : .page
        }
        let path = (s as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path) else { return .missing }
        return path.lowercased().hasSuffix(".txt") ? .text : .media
    }

    private var canStart: Bool {
        [.page, .youtube, .stream, .media].contains(sourceKind) && runner.missingDeps == nil && !updater.isBusy
    }

    var body: some View {
        // Largeur fixe, hauteur dictée par le contenu : la fenêtre épouse ce
        // qu'elle affiche et ne laisse pas de vide sous le dernier élément.
        VStack(alignment: .leading, spacing: 18) {
            header
            if runner.phase == .idle {
                compose.transition(.opacity)
            } else {
                run.transition(.opacity)
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 8)
        .padding(.bottom, 24)
        .frame(width: 600)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor))
        .animation(.easeInOut(duration: 0.25), value: runner.phase)
        .onAppear {
            runner.checkDependencies()
            // `open -a video2transcript --args -source <url ou fichier> [-autostart YES]`
            // (les arguments « -clé valeur » arrivent dans UserDefaults).
            let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            if source.isEmpty, let arg = args["source"] as? String { source = arg }
            if (args["autostart"] as? String) == "YES" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { if canStart { launch() } }
            }
            // `-autoupdate YES` : installe la mise à jour sans attendre le clic (essais).
            let auto = (args["autoupdate"] as? String) == "YES"
            updater.check { if auto { updater.install() } }
        }
        .sheet(isPresented: $showGrabber) {
            if let url = URL(string: cleanSource) {
                GrabberSheet(pageURL: url, onFound: { result in
                    showGrabber = false
                    start(source: result.url, headers: result.headers, name: ContentView.fileName(from: result.title))
                }, onCancel: { showGrabber = false })
            }
        }
        .onDrop(of: [.fileURL, .url], isTargeted: $dropTargeted, perform: handleDrop)
        .confirmationDialog("Arrêter la transcription ?", isPresented: $confirmCancel) {
            Button("Arrêter", role: .destructive) { runner.cancel() }
            Button("Continuer", role: .cancel) {}
        } message: {
            Text("Il n'y a pas de reprise : une nouvelle transcription repartira du début de l'enregistrement.")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 1) {
                Text("video2transcript").font(.system(size: 21, weight: .semibold))
                Text("Met par écrit un cours enregistré, sur ce Mac")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.bottom, 2)
    }

    // MARK: Écran de préparation

    private var compose: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let missing = runner.missingDeps { depsCard(missing) }
            if updater.state != .idle { updateCard }
            dropZone
            settingsCard
            HStack(alignment: .center) {
                Label("Tout se fait sur ce Mac. L'enregistrement et le texte ne sont envoyés nulle part.", systemImage: "lock")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 16)
                Button(action: launch) {
                    Text(sourceKind == .page ? "Ouvrir la page" : "Transcrire").fontWeight(.semibold).padding(.horizontal, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.brand)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(!canStart)
            }
            .padding(.top, 2)
        }
    }

    private var dropZone: some View {
        VStack(spacing: 12) {
            Image(systemName: dropTargeted ? "arrow.down.circle.fill" : "arrow.down.doc")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(Color.brand)
            VStack(spacing: 3) {
                Text("Déposer un fichier ou coller le lien du cours").font(.headline)
                Text("Adresse de la page où se regarde le cours, lien YouTube, ou fichier audio ou vidéo")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                TextField("https://… adresse de la page du cours", text: $source)
                    .textFieldStyle(.roundedBorder)
                Button("Coller") {
                    if let s = NSPasteboard.general.string(forType: .string) {
                        source = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                Button("Choisir…") { chooseFile() }
            }
            sourceHint
        }
        .padding(.vertical, 22)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
        .background(Color.brand.opacity(dropTargeted ? 0.12 : 0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.brand.opacity(dropTargeted ? 0.9 : 0.35), style: StrokeStyle(lineWidth: 1.5, dash: [7, 5]))
        )
        .animation(.easeOut(duration: 0.15), value: dropTargeted)
    }

    @ViewBuilder private var sourceHint: some View {
        switch sourceKind {
        case .empty:
            Text("Copiez l'adresse dans la barre du navigateur, là où vous regardez le cours, puis collez-la ici.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        case .page:
            Label("Page web : elle va s'ouvrir ici. Lancez la vidéo, le son sera repéré tout seul", systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.green)
        case .youtube:
            Label("Vidéo YouTube reconnue : le son sera téléchargé puis transcrit en entier", systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.green)
        case .stream:
            Label("Lien reconnu : le son sera téléchargé puis transcrit en entier", systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.green)
        case .media:
            Label("Fichier reconnu : le son sera extrait puis transcrit en entier", systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.green)
        case .text:
            Label("Ce fichier est déjà du texte : il n'y a rien à transcrire", systemImage: "exclamationmark.circle.fill")
                .font(.caption).foregroundStyle(.orange)
        case .missing:
            Label("Fichier introuvable à cet emplacement", systemImage: "exclamationmark.circle.fill")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    private var settingsCard: some View {
        Card(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                settingRow("Langue parlée") {
                    Picker("", selection: $lang) {
                        Text("Français").tag("fr")
                        Text("Anglais").tag("en")
                        Text("Arabe").tag("ar")
                        Text("Espagnol").tag("es")
                        Text("Allemand").tag("de")
                        Text("Détection automatique").tag("auto")
                    }
                    .labelsHidden().fixedSize()
                }
                Divider()
                settingRow("Précision") {
                    VStack(alignment: .leading, spacing: 4) {
                        Picker("", selection: $model) {
                            ForEach(Precision.all) { Text($0.label).tag($0.key) }
                        }
                        .labelsHidden().fixedSize()
                        if Precision.isIntel {
                            Text("Ce Mac a un processeur Intel : « Rapide » est conseillé, « Meilleure » peut demander environ une heure de calcul par heure de cours.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                Divider()
                settingRow("Enregistrer dans") {
                    Text((outDir as NSString).abbreviatingWithTildeInPath)
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button("Changer…") { chooseFolder() }
                }
                Divider()
                settingRow("Résultat") {
                    Text("Un fichier texte (.txt) avec la transcription complète")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func settingRow<C: View>(_ label: String, @ViewBuilder content: () -> C) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).fontWeight(.medium).frame(width: 130, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
    }

    private func depsCard(_ missing: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "wrench.and.screwdriver.fill").foregroundStyle(.orange).font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text("L'application semble incomplète").fontWeight(.semibold)
                Text("Composants introuvables : \(missing.replacingOccurrences(of: "\n", with: ", ")). Retéléchargez l'application et remplacez celle-ci.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Page de téléchargement") { runner.openDownloadPage() }
                    Button("Revérifier") { runner.checkDependencies() }
                }
                .padding(.top, 4)
            }
            Spacer()
        }
        .padding(14)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var updateCard: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.green).font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                switch updater.state {
                case .downloading(let fraction):
                    Text("Téléchargement de la version \(updater.latestVersion)…").fontWeight(.semibold)
                    ProgressView(value: fraction).tint(.brand)
                    Text("L'application redémarrera toute seule.").font(.callout).foregroundStyle(.secondary)
                case .installing:
                    Text("Installation de la mise à jour…").fontWeight(.semibold)
                    Text("L'application redémarrera toute seule.").font(.callout).foregroundStyle(.secondary)
                case .failed(let message):
                    Text("La mise à jour n'a pas pu s'installer").fontWeight(.semibold)
                    Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                default:
                    Text("La version \(updater.latestVersion) est disponible").fontWeight(.semibold)
                    Text("Vous utilisez la version \(Updater.currentVersion). L'installation se fait ici, puis l'application redémarre.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if updater.state == .available {
                Button("Mettre à jour") { updater.install() }
                    .buttonStyle(.borderedProminent).tint(.brand)
            } else if case .failed = updater.state {
                Button("Page de téléchargement") { NSWorkspace.shared.open(Updater.releasesPage) }
            }
        }
        .padding(14)
        .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: Écran de traitement

    private var run: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch runner.phase {
            case .success: successCard
            case .failure: failureCard
            default: progressCard
            }
            timeline
            if showLog { logBox }
            HStack {
                Button(showLog ? "Masquer le journal" : "Afficher le journal") {
                    withAnimation(.easeInOut(duration: 0.2)) { showLog.toggle() }
                }
                .buttonStyle(.link)
                Spacer()
                if runner.phase == .running {
                    Button("Arrêter") { confirmCancel = true }
                } else {
                    Button(runner.phase == .success ? "Nouvelle transcription" : "Retour") {
                        if runner.phase == .success { source = "" }
                        copied = false
                        runner.reset()
                    }
                    if runner.phase == .failure {
                        Button("Réessayer") { launch() }
                            .buttonStyle(.borderedProminent).tint(.brand)
                    }
                }
            }
        }
    }

    private var progressCard: some View {
        Card(padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(runner.currentStep.map { "Étape \($0.id) sur 2" } ?? "Démarrage")
                            .font(.caption.weight(.semibold)).foregroundStyle(Color.brand)
                            .textCase(.uppercase).tracking(0.6)
                        Text(runner.currentStep?.title ?? "Préparation").font(.system(size: 22, weight: .semibold))
                    }
                    Spacer()
                    Text("\(Int((runner.progress * 100).rounded())) %")
                        .font(.system(size: 30, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.brand)
                }
                Bar(value: runner.progress, height: 12)

                HStack(alignment: .top, spacing: 0) {
                    metric("Audio traité", audioDoneText)
                    metric("Durée du cours", runner.audioTotal.map(Runner.hms) ?? "—")
                    metric("Temps écoulé", Runner.duration(runner.elapsed))
                    metric("Reste (étape)", remainingText)
                }

                if let step = runner.currentStep {
                    Divider()
                    VStack(alignment: .leading, spacing: 5) {
                        Label("Ce qui se passe en ce moment", systemImage: "info.circle")
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text(step.explanation)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text("La fenêtre peut rester en arrière-plan : un son signale la fin.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var audioDoneText: String {
        guard runner.currentStep != nil else { return "—" }
        return Runner.hms(runner.audioDone)
    }

    private var remainingText: String {
        guard let rem = runner.remainingInStep else { return "calcul…" }
        // Arrondi à 10 s : une estimation à la seconde près serait trompeuse.
        return "≈ " + Runner.duration((rem / 10).rounded(.up) * 10)
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(size: 15, weight: .medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var successCard: some View {
        Card(padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.seal.fill").font(.system(size: 34)).foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Transcription terminée").font(.system(size: 22, weight: .semibold))
                        Text(successSummary).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                if let url = runner.resultURL {
                    HStack(spacing: 10) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 36, height: 36)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            Text((url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    // Boutons sur leur propre ligne : à côté du nom de fichier,
                    // leurs libellés étaient tronqués dans une fenêtre étroite.
                    HStack(spacing: 8) {
                        Button("Ouvrir la transcription") { NSWorkspace.shared.open(url) }
                            .buttonStyle(.borderedProminent).tint(.brand)
                            .keyboardShortcut(.defaultAction)
                        Button(copied ? "Texte copié" : "Copier le texte") { copyText(url) }
                        Button("Afficher dans le Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        Spacer()
                    }
                }
                Label("La transcription automatique se trompe surtout sur les noms propres, les termes techniques et les mots étrangers : à relire avant de s'y fier.", systemImage: "eyeglasses")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var successSummary: String {
        var parts: [String] = []
        if let t = runner.audioTotal { parts.append("\(Runner.hms(t)) d'audio transcrites en entier") }
        if let w = runner.wordCount { parts.append("\(Runner.grouped(w)) mots") }
        parts.append("en \(Runner.duration(runner.elapsed))")
        return parts.joined(separator: " · ")
    }

    private var failureCard: some View {
        Card(padding: 20) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 28)).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 6) {
                    Text(failureTitle).font(.system(size: 20, weight: .semibold))
                    Text(runner.errorMessage ?? "Erreur inconnue.")
                        .font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
        }
    }

    private var failureTitle: String {
        if let failed = runner.steps.first(where: { $0.state == .failed }) {
            return "Arrêt pendant : \(failed.title.lowercased())"
        }
        return "La transcription n'a pas abouti"
    }

    private var timeline: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(runner.steps.enumerated()), id: \.element.id) { index, step in
                HStack(alignment: .top, spacing: 14) {
                    VStack(spacing: 0) {
                        stateDot(step.state)
                        if index < runner.steps.count - 1 {
                            Rectangle()
                                .fill(step.state == .done ? Color.green.opacity(0.5) : Color.primary.opacity(0.12))
                                .frame(width: 2)
                                .frame(minHeight: 22)
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            Image(systemName: step.symbol).foregroundStyle(step.state == .running ? Color.brand : .secondary)
                                .frame(width: 18)
                            Text(step.title)
                                .fontWeight(step.state == .running ? .semibold : .regular)
                                .foregroundStyle(step.state == .pending ? .secondary : .primary)
                            Spacer()
                            Text(stateLabel(step.state)).font(.caption).foregroundStyle(.secondary)
                        }
                        if !step.detail.isEmpty, step.state != .pending {
                            Text(step.detail).font(.callout).foregroundStyle(.secondary)
                                .monospacedDigit().lineLimit(2)
                        }
                        if step.state == .running, let f = step.fraction {
                            Bar(value: f, height: 5).padding(.top, 2)
                        }
                    }
                    .padding(.bottom, index < runner.steps.count - 1 ? 16 : 0)
                }
            }
        }
        .padding(.horizontal, 6)
    }

    private func stateLabel(_ state: StepState) -> String {
        switch state {
        case .pending: return "À venir"
        case .running: return "En cours"
        case .done: return "Terminé"
        case .failed: return "Interrompu"
        }
    }

    @ViewBuilder private func stateDot(_ state: StepState) -> some View {
        ZStack {
            switch state {
            case .pending:
                Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 2)
            case .running:
                Circle().fill(Color.brand.opacity(0.18))
                ProgressView().controlSize(.small).scaleEffect(0.7)
            case .done:
                Circle().fill(Color.green)
                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
            case .failed:
                Circle().fill(Color.orange)
                Image(systemName: "exclamationmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
            }
        }
        .frame(width: 24, height: 24)
    }

    private var logBox: some View {
        ScrollView {
            Text(runner.log.isEmpty ? "Aucune sortie pour l'instant." : runner.log)
                .font(.system(size: 11, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(10)
        }
        .frame(height: 130)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.hairline))
    }

    // MARK: Actions

    private func launch() {
        if sourceKind == .page {
            showGrabber = true
            return
        }
        var s = cleanSource
        if !s.hasPrefix("http") { s = (s as NSString).expandingTildeInPath }
        start(source: s)
    }

    /// Titre de page -> nom de fichier acceptable par le Finder.
    static func fileName(from title: String) -> String? {
        let cleaned = title
            .components(separatedBy: CharacterSet(charactersIn: "/:\\\n\r\t"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : String(cleaned.prefix(80))
    }

    private func start(source s: String, headers: String = "", name: String? = nil) {
        let dir = (outDir as NSString).expandingTildeInPath
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch {
            runner.errorMessage = "Impossible de créer le dossier de sortie : \(error.localizedDescription)"
            runner.phase = .failure
            return
        }
        copied = false
        runner.start(source: s, lang: lang, model: Precision.find(model).key, outDir: dir, headers: headers, name: name)
    }

    private func copyText(_ url: URL) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio, .movie, .mpeg4Movie, .mp3, .wav]
        if panel.runModal() == .OK, let url = panel.url { source = url.path }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choisir"
        if panel.runModal() == .OK, let url = panel.url { outDir = url.path }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard runner.phase == .idle, let provider = providers.first else { return false }
        let type = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) ? UTType.fileURL : UTType.url
        provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, _ in
            var url: URL?
            if let data = item as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
            else if let u = item as? URL { url = u }
            guard let url else { return }
            DispatchQueue.main.async { source = url.isFileURL ? url.path : url.absoluteString }
        }
        return true
    }
}

@main
struct Video2TranscriptApp: App {
    var body: some Scene {
        WindowGroup("video2transcript") {
            ContentView()
        }
        .windowResizability(.contentSize)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}
