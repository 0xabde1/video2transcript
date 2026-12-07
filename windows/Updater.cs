using System.IO;
using System.IO.Compression;
using System.Diagnostics;
using System.Net.Http;
using System.Reflection;
using System.Security.Cryptography;
using System.Text.Json;

namespace Video2Transcript;

public sealed record UpdateInfo(Version Version, string Url, string? Sha256);

/// <summary>
/// Mise à jour depuis l'application : la dernière version publiée sur GitHub
/// est téléchargée, vérifiée, puis installée à la place de celle qui tourne.
///
/// Windows interdit d'écraser un programme en cours d'exécution mais permet de
/// le renommer : chaque fichier remplacé est d'abord mis de côté en « .old »,
/// puis supprimé au lancement suivant.
/// </summary>
public static class Updater
{
    public const string ReleasesPage = "https://github.com/0xabde1/video2transcript/releases/latest";
    private const string Feed = "https://api.github.com/repos/0xabde1/video2transcript/releases/latest";
    private const string Asset = "video2transcript-windows-x64.zip";
    private const string Exe = "video2transcript.exe";

    private static readonly HttpClient Http = CreateClient();

    private static HttpClient CreateClient()
    {
        var client = new HttpClient { Timeout = Timeout.InfiniteTimeSpan };
        client.DefaultRequestHeaders.UserAgent.ParseAdd("video2transcript/" + Current.ToString(3));
        client.DefaultRequestHeaders.Accept.ParseAdd("application/vnd.github+json");
        return client;
    }

    public static Version Current
    {
        get
        {
            var v = Assembly.GetExecutingAssembly().GetName().Version ?? new Version(0, 0, 0);
            return new Version(v.Major, v.Minor, Math.Max(0, v.Build));
        }
    }

    /// <summary>La version publiée si elle est plus récente que celle-ci, sinon null.</summary>
    public static async Task<UpdateInfo?> CheckAsync()
    {
        try { return await FetchLatestAsync(); }
        catch { return null; }   // hors ligne, quota de l'API : on réessaiera au prochain lancement
    }

    /// <summary>Comme <see cref="CheckAsync"/>, mais laisse remonter l'erreur (autotest).</summary>
    public static async Task<UpdateInfo?> FetchLatestAsync()
    {
        // V2T_UPDATE_FEED : autre source, pour tester la mise à jour sans publier.
        var feed = Environment.GetEnvironmentVariable("V2T_UPDATE_FEED") is { Length: > 0 } custom ? custom : Feed;
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        using var doc = JsonDocument.Parse(await Http.GetStringAsync(feed, timeout.Token));
        var root = doc.RootElement;
        var tag = root.GetProperty("tag_name").GetString() ?? "";
        if (!Version.TryParse(tag.TrimStart('v', 'V'), out var parsed)) return null;
        var latest = new Version(parsed.Major, parsed.Minor, Math.Max(0, parsed.Build));
        if (latest <= Current) return null;
        foreach (var asset in root.GetProperty("assets").EnumerateArray())
        {
            if (asset.GetProperty("name").GetString() != Asset) continue;
            var url = asset.GetProperty("browser_download_url").GetString();
            if (string.IsNullOrEmpty(url)) return null;
            string? sha = null;
            if (asset.TryGetProperty("digest", out var digest) && digest.ValueKind == JsonValueKind.String &&
                digest.GetString() is { } text && text.StartsWith("sha256:", StringComparison.OrdinalIgnoreCase))
                sha = text["sha256:".Length..];
            return new UpdateInfo(latest, url, sha);
        }
        return null;
    }

    /// <summary>Faux quand l'application est dans un dossier protégé (Program Files…).</summary>
    public static bool CanWriteAppFolder()
    {
        try
        {
            var probe = Path.Combine(AppContext.BaseDirectory, ".maj-" + Guid.NewGuid().ToString("N"));
            File.WriteAllText(probe, "");
            File.Delete(probe);
            return true;
        }
        catch { return false; }
    }

    /// <summary>Télécharge et installe. L'appelant relance ensuite l'application avec <see cref="Restart"/>.</summary>
    public static async Task InstallAsync(UpdateInfo info, IProgress<double> progress, CancellationToken ct)
    {
        if (!CanWriteAppFolder())
            throw new InvalidOperationException("le dossier de l'application n'est pas modifiable");

        try { Directory.Delete(Paths.Update, recursive: true); } catch { /* absent */ }
        Directory.CreateDirectory(Paths.Update);
        var zip = Path.Combine(Paths.Update, Asset);

        using (var response = await Http.GetAsync(info.Url, HttpCompletionOption.ResponseHeadersRead, ct))
        {
            response.EnsureSuccessStatusCode();
            var total = response.Content.Headers.ContentLength ?? 0;
            await using var input = await response.Content.ReadAsStreamAsync(ct);
            await using var output = File.Create(zip);
            var buffer = new byte[1 << 20];
            long done = 0;
            int read;
            while ((read = await input.ReadAsync(buffer, ct)) > 0)
            {
                await output.WriteAsync(buffer.AsMemory(0, read), ct);
                done += read;
                if (total > 0) progress.Report((double)done / total);
            }
        }

        if (info.Sha256 is { } expected)
        {
            await using var stream = File.OpenRead(zip);
            var actual = Convert.ToHexString(await SHA256.HashDataAsync(stream, ct));
            if (!actual.Equals(expected, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("l'archive téléchargée est corrompue (empreinte inattendue)");
        }

        var staged = Path.Combine(Paths.Update, "new");
        await Task.Run(() => ZipFile.ExtractToDirectory(zip, staged), ct);
        // L'archive contient un dossier « video2transcript » ; on accepte aussi une archive à plat.
        var source = File.Exists(Path.Combine(staged, Exe)) ? staged : Path.Combine(staged, "video2transcript");
        if (!File.Exists(Path.Combine(source, Exe)) || !Directory.Exists(Path.Combine(source, "tools")))
            throw new InvalidDataException("l'archive téléchargée est incomplète");

        ct.ThrowIfCancellationRequested();
        await Task.Run(() => Swap(source, AppContext.BaseDirectory));
    }

    /// <summary>Remplace chaque fichier de l'application ; en cas d'échec, remet tout en place.</summary>
    private static void Swap(string source, string target)
    {
        var moved = new List<(string Backup, string Original)>();
        var written = new List<string>();
        try
        {
            foreach (var file in Directory.EnumerateFiles(source, "*", SearchOption.AllDirectories))
            {
                var destination = Path.Combine(target, Path.GetRelativePath(source, file));
                Directory.CreateDirectory(Path.GetDirectoryName(destination)!);
                if (File.Exists(destination))
                {
                    var backup = destination + ".old";
                    File.Move(destination, backup, overwrite: true);
                    moved.Add((backup, destination));
                }
                File.Copy(file, destination);
                written.Add(destination);
            }
        }
        catch
        {
            foreach (var path in written) { try { File.Delete(path); } catch { /* au mieux */ } }
            foreach (var (backup, original) in moved)
            {
                try { File.Move(backup, original, overwrite: true); } catch { /* au mieux */ }
            }
            throw;
        }
    }

    public static void Restart()
    {
        Process.Start(new ProcessStartInfo(Path.Combine(AppContext.BaseDirectory, Exe)) { UseShellExecute = true });
    }

    /// <summary>
    /// Au lancement : supprime ce qu'une mise à jour a laissé. L'ancienne version
    /// peut encore être en train de se fermer, d'où les quelques essais espacés.
    /// </summary>
    public static async Task CleanupAsync()
    {
        try { if (Directory.Exists(Paths.Update)) Directory.Delete(Paths.Update, recursive: true); }
        catch { /* sera écrasé à la prochaine mise à jour */ }
        for (var attempt = 0; attempt < 5; attempt++)
        {
            var left = 0;
            try
            {
                foreach (var old in Directory.EnumerateFiles(AppContext.BaseDirectory, "*.old", SearchOption.AllDirectories))
                {
                    try { File.Delete(old); } catch { left++; }
                }
            }
            catch { left++; }
            if (left == 0) return;
            await Task.Delay(2000);
        }
    }
}
