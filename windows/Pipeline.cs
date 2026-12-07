using System.IO;
using System.Diagnostics;
using System.Globalization;
using System.Net.Http;
using System.Text;
using System.Text.RegularExpressions;

namespace Video2Transcript;

/// <summary>Modèle Whisper proposé à l'utilisateur.</summary>
public sealed record WhisperModel(string Key, string Label, string File, string Size)
{
    public static readonly WhisperModel[] All =
    {
        new("large-v3-turbo", "Meilleure — recommandé (modèle de 1,6 Go)", "ggml-large-v3-turbo.bin", "1,6 Go"),
        new("small", "Rapide — pour un PC modeste (modèle de 470 Mo)", "ggml-small.bin", "470 Mo"),
        new("tiny", "Brouillon — très rapide, peu fiable (75 Mo)", "ggml-tiny.bin", "75 Mo"),
    };

    public static WhisperModel Find(string? key) => All.FirstOrDefault(m => m.Key == key) ?? All[0];
    public string Url => "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/" + File;
    public string LocalPath => Path.Combine(Paths.Models, File);
}

public static class Paths
{
    public static readonly string Data =
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "video2transcript");
    public static readonly string Models = Path.Combine(Data, "models");
    public static readonly string Work = Path.Combine(Data, "work");
    public static readonly string WebData = Path.Combine(Data, "webview");
    /// <summary>Outils retéléchargés après coup (yt-dlp), hors du dossier de l'application.</summary>
    public static readonly string DataTools = Path.Combine(Data, "tools");
    public static readonly string Update = Path.Combine(Data, "update");

    /// <summary>ffmpeg, ffprobe, whisper-cli, yt-dlp et qjs sont livrés à côté de l'exécutable.</summary>
    public static readonly string Tools = Path.Combine(AppContext.BaseDirectory, "tools");
    public static string Tool(string name) => Path.Combine(Tools, name + ".exe");

    public static readonly string FreshYtDlp = Path.Combine(DataTools, "yt-dlp.exe");

    /// <summary>
    /// yt-dlp vieillit vite (YouTube change souvent) : entre la copie livrée et
    /// celle retéléchargée depuis, la plus récente l'emporte.
    /// </summary>
    public static string YtDlp
    {
        get
        {
            var bundled = Tool("yt-dlp");
            if (!File.Exists(FreshYtDlp)) return bundled;
            if (!File.Exists(bundled)) return FreshYtDlp;
            return File.GetLastWriteTimeUtc(FreshYtDlp) > File.GetLastWriteTimeUtc(bundled) ? FreshYtDlp : bundled;
        }
    }
}

public static class YouTube
{
    /// <summary>Vrai pour l'adresse d'une vidéo YouTube (pas pour l'accueil ou une chaîne).</summary>
    public static bool IsVideo(string url)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https")) return false;
        var host = uri.Host.ToLowerInvariant();
        var path = uri.AbsolutePath;
        if (host is "youtu.be" or "www.youtu.be") return path.Length > 1;
        if (host != "youtube.com" && !host.EndsWith(".youtube.com") &&
            host != "youtube-nocookie.com" && !host.EndsWith(".youtube-nocookie.com")) return false;
        return path == "/watch" || path.StartsWith("/shorts/") || path.StartsWith("/live/") ||
               path.StartsWith("/embed/");
    }
}

/// <summary>Étapes : 0 = préparation (modèle), 1 = récupération du son, 2 = transcription.</summary>
public sealed record Update(int Step, double? Fraction = null, string? Detail = null,
    double? AudioDone = null, double? AudioTotal = null, string? Log = null, bool StepDone = false);

public sealed record PipelineResult(string TextPath, int Words, double AudioSeconds);

public sealed class PipelineException : Exception
{
    public PipelineException(string message) : base(message) { }
}

public sealed class Pipeline
{
    private static readonly HttpClient Http = new() { Timeout = Timeout.InfiniteTimeSpan };
    private static readonly Regex FfmpegTime = new(@"time=(\d+):(\d\d):(\d\d)", RegexOptions.Compiled);
    private static readonly Regex WhisperStamp = new(@"--> (\d\d):(\d\d):(\d\d)", RegexOptions.Compiled);

    private readonly IProgress<Update> _progress;
    private readonly CancellationToken _ct;
    private Process? _current;

    public Pipeline(IProgress<Update> progress, CancellationToken ct)
    {
        _progress = progress;
        _ct = ct;
        ct.Register(() =>
        {
            try { _current?.Kill(entireProcessTree: true); } catch { /* déjà terminé */ }
        });
    }

    public static bool ModelPresent(WhisperModel model) =>
        File.Exists(model.LocalPath) && new FileInfo(model.LocalPath).Length > 1_000_000;

    public async Task<PipelineResult> RunAsync(string source, string headers, string lang,
        WhisperModel model, string outDir, string? name)
    {
        foreach (var tool in new[] { "ffmpeg", "ffprobe", "whisper-cli" })
            if (!File.Exists(Paths.Tool(tool)))
                throw new PipelineException(
                    $"Le composant « {tool}.exe » est introuvable dans le dossier « tools » à côté de l'application. " +
                    "Décompressez à nouveau l'archive complète, sans déplacer video2transcript.exe hors de son dossier.");

        var work = Path.Combine(Paths.Work, Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(work);
        Directory.CreateDirectory(outDir);
        try
        {
            if (!ModelPresent(model)) await DownloadModelAsync(model);
            _progress.Report(new Update(0, StepDone: true));

            // YouTube ne donne pas d'adresse de flux lisible par ffmpeg : yt-dlp
            // télécharge la piste son, ffmpeg la convertit ensuite comme un fichier.
            var media = source;
            string? title = null;
            var downloaded = 0.0;
            if (YouTube.IsVideo(source))
            {
                (media, title) = await DownloadYouTubeAsync(source, work);
                headers = "";
                downloaded = YouTubeShare;
            }

            var wav = Path.Combine(work, "audio.wav");
            var seconds = await ExtractAudioAsync(media, headers, wav, downloaded);
            _progress.Report(new Update(1, 1, $"{Fmt.Hms(seconds)} de son récupérées", seconds, seconds, StepDone: true));

            var text = await TranscribeAsync(wav, lang, model, seconds, work);
            var target = UniquePath(outDir, CleanName(name) ?? CleanName(title) ?? DefaultName(source));
            File.Copy(text, target);
            var words = File.ReadAllText(target).Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Length;
            _progress.Report(new Update(2, 1, $"{Fmt.Grouped(words)} mots transcrits", seconds, seconds, StepDone: true));
            return new PipelineResult(target, words, seconds);
        }
        finally
        {
            try { Directory.Delete(work, recursive: true); } catch { /* fichiers encore ouverts */ }
        }
    }

    // ------------------------------------------------------------ modèle

    private async Task DownloadModelAsync(WhisperModel model)
    {
        Directory.CreateDirectory(Paths.Models);
        var part = model.LocalPath + ".part";
        _progress.Report(new Update(0, 0, $"Téléchargement du modèle ({model.Size})…", Log: "modèle : " + model.Url));
        try
        {
            using var response = await Http.GetAsync(model.Url, HttpCompletionOption.ResponseHeadersRead, _ct);
            response.EnsureSuccessStatusCode();
            var total = response.Content.Headers.ContentLength ?? 0;
            await using var input = await response.Content.ReadAsStreamAsync(_ct);
            await using (var output = File.Create(part))
            {
                var buffer = new byte[1 << 20];
                long done = 0;
                var lastReport = Stopwatch.StartNew();
                int read;
                while ((read = await input.ReadAsync(buffer, _ct)) > 0)
                {
                    await output.WriteAsync(buffer.AsMemory(0, read), _ct);
                    done += read;
                    if (lastReport.ElapsedMilliseconds < 400) continue;
                    lastReport.Restart();
                    _progress.Report(new Update(0, total > 0 ? (double)done / total : null,
                        total > 0
                            ? $"Modèle : {done / 1048576} Mo téléchargés sur {total / 1048576} Mo"
                            : $"Modèle : {done / 1048576} Mo téléchargés"));
                }
            }
            File.Move(part, model.LocalPath, overwrite: true);
        }
        catch (OperationCanceledException) { TryDelete(part); throw; }
        catch (Exception e)
        {
            TryDelete(part);
            throw new PipelineException(
                "Le téléchargement du modèle de reconnaissance vocale a échoué. Vérifiez la connexion internet puis réessayez. " +
                $"({e.Message})");
        }
    }

    // ------------------------------------------------------------ YouTube

    /// <summary>Part de l'étape « récupération du son » prise par le téléchargement YouTube.</summary>
    private const double YouTubeShare = 0.9;
    private const string YtDlpUrl = "https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe";
    private static readonly Regex YtPercent = new(@"^PROG\s+(\d+(?:\.\d+)?)%", RegexOptions.Compiled);

    /// <summary>Refus que mettre yt-dlp à jour ne lèvera pas.</summary>
    private static readonly string[] YtFinalErrors =
    {
        "Private video", "unavailable", "confirm your age", "members-only", "members only",
        "not available in your country", "has been removed", "This live event", "Premieres in",
        "account has been terminated", "is not a valid URL", "Incomplete YouTube ID",
    };

    private sealed record YtResult(string? File, string? Title, string Error);

    private async Task<(string File, string? Title)> DownloadYouTubeAsync(string url, string work)
    {
        if (!File.Exists(Paths.YtDlp))
            throw new PipelineException(
                "Le composant « yt-dlp.exe », nécessaire pour YouTube, est introuvable dans le dossier « tools » " +
                "à côté de l'application. Décompressez à nouveau l'archive complète.");

        _progress.Report(new Update(1, null, "Connexion à YouTube…"));
        var result = await RunYtDlpAsync(url, work);
        if (result.File is null && result.Error.Length > 0 &&
            !YtFinalErrors.Any(e => result.Error.Contains(e, StringComparison.OrdinalIgnoreCase)) &&
            await RefreshYtDlpAsync())
        {
            _progress.Report(new Update(1, null, "Nouvel essai avec le composant YouTube à jour…",
                Log: "yt-dlp mis à jour, nouvel essai"));
            result = await RunYtDlpAsync(url, work);
        }
        if (result.File is null)
            throw new PipelineException(result.Error.Length > 0
                ? "YouTube n'a pas donné accès à cette vidéo : " + result.Error
                : "Cette vidéo YouTube n'est pas téléchargeable : c'est peut-être un direct en cours. " +
                  "Réessayez une fois la diffusion terminée.");
        return (result.File, result.Title);
    }

    private async Task<YtResult> RunYtDlpAsync(string url, string work)
    {
        foreach (var old in Directory.GetFiles(work, "yt.*")) TryDelete(old);
        var args = new List<string>
        {
            "--ignore-config", "--no-warnings", "--no-playlist", "--playlist-items", "1",
            "--match-filters", "!is_live",
            "-f", "bestaudio/best", "-o", Path.Combine(work, "yt.%(ext)s"),
            // Titre en JSON échappé : pur ASCII, quel que soit l'encodage de la console.
            "--print", "before_dl:TITLE %(title)j", "--print", "before_dl:DURATION %(duration)s",
            "--no-simulate", "--newline", "--progress",
            "--progress-template", "download:PROG %(progress._percent_str)s",
        };
        // YouTube impose l'exécution de JavaScript pour livrer certains formats.
        var qjs = Paths.Tool("qjs");
        if (File.Exists(qjs)) args.AddRange(new[] { "--js-runtimes", "quickjs:" + qjs });
        args.Add(url);

        string? title = null;
        double? total = null;
        var errors = new StringBuilder();
        var exit = await RunAsync("yt-dlp", args,
            onOutput: line =>
            {
                if (line.StartsWith("TITLE "))
                {
                    try { title = System.Text.Json.JsonSerializer.Deserialize<string>(line[6..]); }
                    catch { /* titre illisible : nom par défaut */ }
                    if (title is not null) _progress.Report(new Update(1, Log: "titre : " + title));
                }
                else if (line.StartsWith("DURATION ") &&
                         double.TryParse(line[9..].Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out var d) && d > 0)
                {
                    total = d;
                    _progress.Report(new Update(1, 0, $"Vidéo de {Fmt.Hms(d)} — téléchargement du son…",
                        0, d, "durée : " + Fmt.Hms(d)));
                }
                else if (YtPercent.Match(line) is { Success: true } m &&
                         double.TryParse(m.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var percent))
                {
                    var f = Math.Clamp(percent / 100, 0, 1);
                    _progress.Report(new Update(1, f * YouTubeShare,
                        $"Téléchargement depuis YouTube : {percent:0} %", total is > 0 ? f * total.Value : null, total));
                }
            },
            onError: line => errors.AppendLine(line));
        _ct.ThrowIfCancellationRequested();

        var file = Directory.GetFiles(work, "yt.*")
            .FirstOrDefault(f => !f.EndsWith(".part") && !f.EndsWith(".ytdl"));
        if (exit == 0 && file is not null) return new YtResult(file, title, "");
        var error = errors.ToString().Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .LastOrDefault(l => l.StartsWith("ERROR:"));
        error = error is null ? Short(errors.ToString()) : error["ERROR:".Length..].Trim();
        if (exit == 0) error = "";   // rien d'écrit sans erreur : vidéo écartée par le filtre des directs
        else if (exit == -1073741515)
            error = "il manque le « Microsoft Visual C++ Redistributable » sur ce PC. " +
                    "Installez-le depuis https://aka.ms/vs/17/release/vc_redist.x64.exe puis réessayez.";
        _progress.Report(new Update(1, Log: $"yt-dlp : code {exit} — {error}"));
        return new YtResult(null, title, error.Length > 300 ? error[..300] + "…" : error);
    }

    /// <summary>
    /// Télécharge le dernier yt-dlp dans le dossier de données. Faux si la copie
    /// utilisée est déjà récente ou si le téléchargement échoue.
    /// </summary>
    private async Task<bool> RefreshYtDlpAsync()
    {
        try
        {
            if (File.Exists(Paths.YtDlp) &&
                DateTime.UtcNow - File.GetLastWriteTimeUtc(Paths.YtDlp) < TimeSpan.FromHours(20)) return false;
            _progress.Report(new Update(1, null, "Mise à jour du composant YouTube…", Log: "yt-dlp : " + YtDlpUrl));
            Directory.CreateDirectory(Paths.DataTools);
            var part = Paths.FreshYtDlp + ".part";
            using (var response = await Http.GetAsync(YtDlpUrl, HttpCompletionOption.ResponseHeadersRead, _ct))
            {
                response.EnsureSuccessStatusCode();
                await using var output = File.Create(part);
                await response.Content.CopyToAsync(output, _ct);
            }
            if (new FileInfo(part).Length < 1_000_000) { TryDelete(part); return false; }
            File.Move(part, Paths.FreshYtDlp, overwrite: true);
            File.SetLastWriteTimeUtc(Paths.FreshYtDlp, DateTime.UtcNow);
            return true;
        }
        catch (OperationCanceledException) { throw; }
        catch { return false; }
    }

    // ------------------------------------------------------------ son

    private async Task<double> ExtractAudioAsync(string source, string headers, string wav, double before = 0)
    {
        // « before » : part de l'étape déjà accomplie avant l'extraction (téléchargement YouTube).
        double Scaled(double fraction) => before + (1 - before) * fraction;

        var isUrl = source.StartsWith("http://", StringComparison.OrdinalIgnoreCase) ||
                    source.StartsWith("https://", StringComparison.OrdinalIgnoreCase);
        var headerArgs = isUrl && headers.Length > 0 ? new[] { "-headers", headers } : Array.Empty<string>();

        _progress.Report(new Update(1, null, "Analyse de la source…"));
        var probe = await CaptureAsync("ffprobe",
            new[] { "-v", "error" }.Concat(headerArgs)
                .Concat(new[] { "-show_entries", "stream=codec_type", "-of", "csv=p=0", source }));
        if (probe.ExitCode != 0)
            throw new PipelineException("La source est illisible : " + Short(probe.Error));
        if (!probe.Output.Contains("audio"))
            throw new PipelineException(
                "Cette source n'a pas de piste son (flux vidéo seul). Collez plutôt l'adresse de la page du cours : " +
                "l'application y repérera elle-même le flux qui contient le son.");

        double? total = null;
        var duration = await CaptureAsync("ffprobe",
            new[] { "-v", "error" }.Concat(headerArgs)
                .Concat(new[] { "-show_entries", "format=duration", "-of", "csv=p=0", source }));
        if (double.TryParse(duration.Output.Trim().Split('\n')[0].Trim(), NumberStyles.Float,
                CultureInfo.InvariantCulture, out var d) && d > 0)
        {
            total = d;
            _progress.Report(new Update(1, Scaled(0), $"Enregistrement de {Fmt.Hms(d)} — récupération du son…",
                0, d, "durée : " + Fmt.Hms(d)));
        }

        var args = new List<string> { "-nostdin", "-y", "-loglevel", "error", "-stats" };
        args.AddRange(headerArgs);
        args.AddRange(new[] { "-i", source, "-vn", "-ac", "1", "-ar", "16000", "-f", "wav", wav });
        var started = Stopwatch.StartNew();
        var errors = new StringBuilder();
        var exit = await RunAsync("ffmpeg", args, onError: line =>
        {
            var m = FfmpegTime.Match(line);
            if (!m.Success) { errors.AppendLine(line); return; }
            var t = Seconds(m);
            _progress.Report(total is > 0
                ? new Update(1, Scaled(Math.Min(1, t / total.Value)),
                    $"{Fmt.Hms(t)} de son récupérées sur {Fmt.Hms(total.Value)}", t, total)
                // Durée inconnue : la barre avance sans prétendre être finie.
                : new Update(1, Scaled(0.9 * (1 - Math.Exp(-started.Elapsed.TotalSeconds / 60))),
                    $"{Fmt.Hms(t)} de son récupérées", t));
        });
        _ct.ThrowIfCancellationRequested();
        if (exit != 0 || !File.Exists(wav))
            throw new PipelineException("Le téléchargement ou l'extraction du son a échoué : " + Short(errors.ToString()));

        // 16 kHz, mono, 16 bits : 32 000 octets par seconde après l'en-tête.
        return Math.Max(0, (new FileInfo(wav).Length - 44) / 32000.0);
    }

    // ------------------------------------------------------------ transcription

    private async Task<string> TranscribeAsync(string wav, string lang, WhisperModel model, double total, string work)
    {
        _progress.Report(new Update(2, 0, "Chargement du modèle de reconnaissance vocale…", 0, total));
        var outBase = Path.Combine(work, "transcript");
        var threads = Math.Clamp(Environment.ProcessorCount - 1, 2, 12);
        var errors = new StringBuilder();
        var exit = await RunAsync("whisper-cli",
            new[]
            {
                "-m", model.LocalPath, "-l", lang, "-f", wav, "-otxt", "-of", outBase,
                "-t", threads.ToString(CultureInfo.InvariantCulture),
            },
            onOutput: line =>
            {
                var m = WhisperStamp.Match(line);
                if (!m.Success) return;
                var t = Seconds(m);
                _progress.Report(new Update(2, total > 0 ? Math.Min(1, t / total) : null,
                    $"{Fmt.Hms(t)} d'audio transcrites sur {Fmt.Hms(total)}", t, total));
            },
            onError: line => errors.AppendLine(line));
        _ct.ThrowIfCancellationRequested();
        var text = outBase + ".txt";
        if (exit != 0 || !File.Exists(text) || new FileInfo(text).Length == 0)
        {
            var detail = Short(errors.ToString());
            // -1073741515 = 0xC0000135 : une DLL système manque au lancement.
            if (exit == -1073741515)
                detail = "il manque le « Microsoft Visual C++ Redistributable » sur ce PC. " +
                         "Installez-le depuis https://aka.ms/vs/17/release/vc_redist.x64.exe puis réessayez.";
            throw new PipelineException("La transcription a échoué : " + detail);
        }
        return text;
    }

    // ------------------------------------------------------------ processus

    private sealed record Captured(int ExitCode, string Output, string Error);

    private async Task<Captured> CaptureAsync(string tool, IEnumerable<string> args)
    {
        var output = new StringBuilder();
        var error = new StringBuilder();
        var exit = await RunAsync(tool, args, l => output.AppendLine(l), l => error.AppendLine(l));
        _ct.ThrowIfCancellationRequested();
        return new Captured(exit, output.ToString(), error.ToString());
    }

    private async Task<int> RunAsync(string tool, IEnumerable<string> args,
        Action<string>? onOutput = null, Action<string>? onError = null)
    {
        var info = new ProcessStartInfo(tool == "yt-dlp" ? Paths.YtDlp : Paths.Tool(tool))
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8,
            WorkingDirectory = Paths.Tools,
        };
        foreach (var a in args) info.ArgumentList.Add(a);

        using var process = new Process { StartInfo = info };
        try { process.Start(); }
        catch (Exception e) { throw new PipelineException($"Impossible de lancer {tool}.exe : {e.Message}"); }
        _current = process;
        // ffmpeg réécrit sa ligne de progression avec un retour chariot seul :
        // on découpe donc nous-mêmes sur \r comme sur \n.
        var stdout = PumpAsync(process.StandardOutput, onOutput);
        var stderr = PumpAsync(process.StandardError, onError);
        try { await process.WaitForExitAsync(_ct); }
        catch (OperationCanceledException)
        {
            try { process.Kill(entireProcessTree: true); } catch { /* déjà terminé */ }
            throw;
        }
        await Task.WhenAll(stdout, stderr);
        _current = null;
        return process.ExitCode;
    }

    private static async Task PumpAsync(StreamReader reader, Action<string>? onLine)
    {
        var buffer = new char[4096];
        var line = new StringBuilder();
        int read;
        while ((read = await reader.ReadAsync(buffer, 0, buffer.Length)) > 0)
        {
            for (var i = 0; i < read; i++)
            {
                var c = buffer[i];
                if (c is '\r' or '\n')
                {
                    if (line.Length > 0) { onLine?.Invoke(line.ToString()); line.Clear(); }
                }
                else line.Append(c);
            }
        }
        if (line.Length > 0) onLine?.Invoke(line.ToString());
    }

    // ------------------------------------------------------------ outils

    private static double Seconds(Match m) =>
        int.Parse(m.Groups[1].Value) * 3600 + int.Parse(m.Groups[2].Value) * 60 + int.Parse(m.Groups[3].Value);

    private static string Short(string s)
    {
        s = s.Trim();
        if (s.Length == 0) return "aucun détail disponible.";
        var lines = s.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        var tail = string.Join(" ", lines.TakeLast(3));
        return tail.Length > 400 ? tail[..400] + "…" : tail;
    }

    private static string DefaultName(string source)
    {
        if (source.StartsWith("http", StringComparison.OrdinalIgnoreCase))
            return "transcription-" + DateTime.Now.ToString("yyyyMMdd-HHmm");
        return Path.GetFileNameWithoutExtension(source);
    }

    public static string? CleanName(string? name)
    {
        if (string.IsNullOrWhiteSpace(name)) return null;
        var invalid = Path.GetInvalidFileNameChars();
        var cleaned = new string(name.Select(c => invalid.Contains(c) ? ' ' : c).ToArray()).Trim().TrimEnd('.');
        if (cleaned.Length > 80) cleaned = cleaned[..80].Trim();
        return cleaned.Length == 0 ? null : cleaned;
    }

    /// <summary>Ne jamais écraser une transcription existante.</summary>
    private static string UniquePath(string dir, string name)
    {
        var path = Path.Combine(dir, name + ".txt");
        for (var i = 2; File.Exists(path); i++) path = Path.Combine(dir, $"{name}-{i}.txt");
        return path;
    }

    private static void TryDelete(string path)
    {
        try { File.Delete(path); } catch { /* sans importance */ }
    }
}

public static class Fmt
{
    /// <summary>Durée d'audio, toujours h:mm:ss — 7785 -> « 2:09:45 ».</summary>
    public static string Hms(double t)
    {
        var s = Math.Max(0, (int)Math.Round(t));
        return $"{s / 3600}:{s % 3600 / 60:00}:{s % 60:00}";
    }

    /// <summary>Temps d'attente en clair — 192 -> « 3 min 12 s ».</summary>
    public static string Duration(double t)
    {
        var s = Math.Max(0, (int)Math.Round(t));
        if (s >= 3600) return $"{s / 3600} h {s % 3600 / 60:00} min";
        if (s >= 60) return $"{s / 60} min {s % 60:00} s";
        return $"{s} s";
    }

    public static string Grouped(int n) => n.ToString("N0", CultureInfo.GetCultureInfo("fr-FR"));
}
