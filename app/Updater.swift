import SwiftUI
import AppKit
import CryptoKit

// Mise à jour depuis l'application : la dernière version publiée sur GitHub est
// téléchargée, vérifiée, puis mise à la place de celle qui tourne. L'application
// redémarre ensuite toute seule.

final class Updater: NSObject, ObservableObject, URLSessionDownloadDelegate {
    enum State: Equatable {
        case idle
        case available
        case downloading(Double)
        case installing
        case failed(String)
    }

    @Published var state: State = .idle
    @Published var latestVersion = ""

    static let releasesPage = URL(string: "https://github.com/0xabde1/video2transcript/releases/latest")!
    private static let feed = "https://api.github.com/repos/0xabde1/video2transcript/releases/latest"
    private static let asset = "video2transcript-macos.zip"

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    var isBusy: Bool {
        switch state {
        case .downloading, .installing: return true
        default: return false
        }
    }

    private var assetURL: URL?
    private var sha256: String?
    private lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: .main)

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // MARK: Recherche

    /// Interroge GitHub ; `then` est appelé si une version plus récente existe.
    func check(then: (() -> Void)? = nil) {
        // V2T_UPDATE_FEED : autre source, pour tester la mise à jour sans publier.
        let custom = ProcessInfo.processInfo.environment["V2T_UPDATE_FEED"] ?? ""
        guard let url = URL(string: custom.isEmpty ? Updater.feed : custom) else { return }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("video2transcript/\(Updater.currentVersion)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, _, _ in
            // Hors ligne ou quota de l'API atteint : on réessaiera au prochain lancement.
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String,
                  let assets = json["assets"] as? [[String: Any]] else { return }
            let version = tag.hasPrefix("v") || tag.hasPrefix("V") ? String(tag.dropFirst()) : tag
            guard Updater.isNewer(version, than: Updater.currentVersion),
                  let asset = assets.first(where: { $0["name"] as? String == Updater.asset }),
                  let link = asset["browser_download_url"] as? String,
                  let download = URL(string: link) else { return }
            var sha: String?
            if let digest = asset["digest"] as? String, digest.lowercased().hasPrefix("sha256:") {
                sha = String(digest.dropFirst("sha256:".count)).lowercased()
            }
            DispatchQueue.main.async {
                self.assetURL = download
                self.sha256 = sha
                self.latestVersion = version
                self.state = .available
                then?()
            }
        }.resume()
    }

    /// Compare deux versions « 1.10.2 » nombre par nombre.
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }
        let y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0
            let r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    // MARK: Installation

    func install() {
        guard state == .available, let assetURL else { return }
        let bundle = Bundle.main.bundleURL
        // Ouverte depuis le dossier Téléchargements sans avoir été déplacée, l'app
        // tourne sur une copie en lecture seule : il n'y a rien à remplacer.
        guard !bundle.path.contains("/AppTranslocation/"),
              FileManager.default.isWritableFile(atPath: bundle.deletingLastPathComponent().path) else {
            state = .failed("Glissez d'abord l'application dans le dossier Applications, ou téléchargez la nouvelle version à la main.")
            return
        }
        state = .downloading(0)
        session.downloadTask(with: assetURL).resume()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        state = .downloading(min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            state = .failed("Le téléchargement a échoué (code \(http.statusCode)).")
            return
        }
        // Le fichier temporaire disparaît au retour de cette méthode : on le met de côté tout de suite.
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("video2transcript-maj-\(UUID().uuidString)")
        let zip = work.appendingPathComponent(Updater.asset)
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: location, to: zip)
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        state = .installing
        let expected = sha256
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try Updater.apply(zip: zip, work: work, sha256: expected)
                DispatchQueue.main.async { Updater.relaunch() }
            } catch {
                try? FileManager.default.removeItem(at: work)
                DispatchQueue.main.async {
                    self.state = .failed("Rien n'a été modifié (\(error.localizedDescription)). Vous pouvez télécharger la nouvelle version à la main.")
                }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { state = .failed("Le téléchargement a échoué : \(error.localizedDescription)") }
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            throw Failure(message: "\((tool as NSString).lastPathComponent) a échoué (code \(p.terminationStatus))")
        }
    }

    private static func apply(zip: URL, work: URL, sha256: String?) throws {
        let fm = FileManager.default
        if let sha256 {
            let data = try Data(contentsOf: zip, options: .mappedIfSafe)
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == sha256 else { throw Failure(message: "archive corrompue, empreinte inattendue") }
        }

        let unpacked = work.appendingPathComponent("contenu")
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
        let fresh = unpacked.appendingPathComponent("video2transcript.app")
        guard fm.fileExists(atPath: fresh.appendingPathComponent("Contents/MacOS/video2transcript").path),
              fm.fileExists(atPath: fresh.appendingPathComponent("Contents/Resources/video2transcript").path) else {
            throw Failure(message: "archive incomplète")
        }
        try? run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", fresh.path])

        // La nouvelle version est d'abord copiée à côté de l'actuelle (même
        // volume), puis les deux sont échangées par simple renommage : en cas
        // d'échec, l'application en place n'a pas bougé.
        let bundle = Bundle.main.bundleURL
        let parent = bundle.deletingLastPathComponent()
        let staged = parent.appendingPathComponent(".video2transcript-nouvelle.app")
        let backup = parent.appendingPathComponent(".video2transcript-ancienne.app")
        try? fm.removeItem(at: staged)
        try? fm.removeItem(at: backup)
        do {
            try fm.copyItem(at: fresh, to: staged)
            try fm.moveItem(at: bundle, to: backup)
        } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
        do {
            try fm.moveItem(at: staged, to: bundle)
        } catch {
            try? fm.moveItem(at: backup, to: bundle)
            try? fm.removeItem(at: staged)
            throw error
        }
        try? fm.removeItem(at: backup)
        try? fm.removeItem(at: work)
    }

    /// Rouvre l'application une fois celle-ci fermée.
    private static func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open -n \"$0\"", Bundle.main.bundleURL.path]
        try? p.run()
        NSApp.terminate(nil)
    }
}
