using System.IO;
using System.Diagnostics;
using System.Net.Http;
using System.Text;

namespace Video2Transcript;

public sealed record GrabResult(string Url, string Headers, string Title);

/// <summary>
/// Parmi les adresses de flux vues sur une page, choisit celle qui contient le
/// son. Même logique que la version macOS (app/Grabber.swift).
/// </summary>
public static class Picker
{
    public const string UserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(12) };
    private static readonly string[] MediaExtensions =
        { ".m3u8", ".mp4", ".m4a", ".mp3", ".m4v", ".mov", ".webm", ".aac", ".ogg", ".wav" };
    private static readonly string[] AudioExtensions = { ".mp3", ".m4a", ".aac", ".ogg", ".wav" };

    private static string PathOf(string url)
    {
        var cut = url.IndexOfAny(new[] { '?', '#' });
        return (cut >= 0 ? url[..cut] : url).ToLowerInvariant();
    }

    public static bool LooksLikeMedia(string url) =>
        url.StartsWith("http", StringComparison.OrdinalIgnoreCase) &&
        MediaExtensions.Any(e => PathOf(url).EndsWith(e));

    public static bool IsPlaylist(string url) => PathOf(url).EndsWith(".m3u8");

    /// <summary>En-têtes au format ffmpeg : une ligne par en-tête, terminée par CRLF.</summary>
    public static string Headers(string referer, string cookie)
    {
        var sb = new StringBuilder();
        if (referer.Length > 0) sb.Append("Referer: ").Append(referer).Append("\r\n");
        if (cookie.Length > 0) sb.Append("Cookie: ").Append(cookie).Append("\r\n");
        return sb.ToString();
    }

    /// <param name="cookieFor">Renvoie l'en-tête Cookie à rejouer pour une adresse donnée.</param>
    public static async Task<(string Url, string Headers)?> PickAsync(
        IReadOnlyList<string> pool, string referer, Func<string, Task<string>> cookieFor)
    {
        var playlists = pool.Where(IsPlaylist).ToList();
        // Dès qu'il y a du HLS, les .mp4 vus sont des segments, pas le cours entier.
        var candidates = playlists.Count > 0 ? playlists : pool.ToList();
        var ranked = new List<(int Rank, string Url)>();

        foreach (var url in candidates)
        {
            if (!IsPlaylist(url))
            {
                ranked.Add((AudioExtensions.Any(e => PathOf(url).EndsWith(e)) ? 3 : 4, url));
                continue;
            }
            var name = PathOf(url)[(PathOf(url).LastIndexOf('/') + 1)..];
            var text = await FetchAsync(url, Headers(referer, await cookieFor(url)));
            if (text is null || !text.Contains("#EXT-X-STREAM-INF"))
            {
                // Playlist de média : son nom est le seul indice avant vérification.
                ranked.Add((name.Contains("audio") ? 0 : 3, url));
                continue;
            }

            // Playlist maîtresse : elle dit elle-même où est le son.
            var lines = text.Split('\n').Select(l => l.Trim()).ToArray();
            var audio = new List<(bool Default, string Url)>();
            var variants = new List<(long Bandwidth, string Url)>();
            for (var i = 0; i < lines.Length; i++)
            {
                var line = lines[i];
                if (line.StartsWith("#EXT-X-MEDIA") && line.Contains("TYPE=AUDIO") &&
                    Attribute(line, "URI") is { } uri && Resolve(url, uri) is { } audioUrl)
                    audio.Add((line.Contains("DEFAULT=YES"), audioUrl));
                if (!line.StartsWith("#EXT-X-STREAM-INF")) continue;
                var bandwidth = long.TryParse(Attribute(line, "BANDWIDTH"), out var b) ? b : long.MaxValue;
                var next = lines.Skip(i + 1).FirstOrDefault(l => l.Length > 0 && !l.StartsWith('#'));
                if (next is not null && Resolve(url, next) is { } variantUrl) variants.Add((bandwidth, variantUrl));
            }
            ranked.AddRange(audio.OrderByDescending(a => a.Default).Select(a => (0, a.Url)));
            // Sans piste séparée, le son est mêlé à l'image : la variante la plus
            // légère suffit et se télécharge plus vite.
            if (variants.Count > 0) ranked.Add((1, variants.MinBy(v => v.Bandwidth).Url));
            ranked.Add((2, url));
        }

        var tried = new HashSet<string>();
        foreach (var (_, url) in ranked.OrderBy(r => r.Rank).Take(8))
        {
            if (!tried.Add(url)) continue;
            var headers = Headers(referer, await cookieFor(url));
            if (await HasAudioAsync(url, headers)) return (url, headers);
        }
        return null;
    }

    private static string? Attribute(string line, string name)
    {
        var at = line.IndexOf(name + "=", StringComparison.Ordinal);
        if (at < 0) return null;
        var rest = line[(at + name.Length + 1)..];
        if (rest.StartsWith('"'))
        {
            var end = rest.IndexOf('"', 1);
            return end > 0 ? rest[1..end] : null;
        }
        var comma = rest.IndexOf(',');
        return comma >= 0 ? rest[..comma] : rest;
    }

    private static string? Resolve(string baseUrl, string relative) =>
        Uri.TryCreate(new Uri(baseUrl), relative, out var abs) ? abs.AbsoluteUri : null;

    private static async Task<string?> FetchAsync(string url, string headers)
    {
        try
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, url);
            request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
            foreach (var line in headers.Split("\r\n", StringSplitOptions.RemoveEmptyEntries))
            {
                var colon = line.IndexOf(':');
                if (colon > 0) request.Headers.TryAddWithoutValidation(line[..colon].Trim(), line[(colon + 1)..].Trim());
            }
            using var response = await Http.SendAsync(request);
            if (!response.IsSuccessStatusCode) return null;
            var text = await response.Content.ReadAsStringAsync();
            return text.Length < 2_000_000 ? text : null;
        }
        catch { return null; }
    }

    private static async Task<bool> HasAudioAsync(string url, string headers)
    {
        var info = new ProcessStartInfo(Paths.Tool("ffprobe"))
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };
        info.ArgumentList.Add("-v");
        info.ArgumentList.Add("error");
        if (headers.Length > 0)
        {
            info.ArgumentList.Add("-headers");
            info.ArgumentList.Add(headers);
        }
        foreach (var a in new[] { "-show_entries", "stream=codec_type", "-of", "csv=p=0", url })
            info.ArgumentList.Add(a);
        try
        {
            using var process = Process.Start(info);
            if (process is null) return false;
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(25));
            var output = process.StandardOutput.ReadToEndAsync();
            _ = process.StandardError.ReadToEndAsync();
            try { await process.WaitForExitAsync(timeout.Token); }
            catch (OperationCanceledException)
            {
                try { process.Kill(entireProcessTree: true); } catch { /* déjà terminé */ }
                return false;
            }
            return (await output).Contains("audio");
        }
        catch { return false; }
    }
}
