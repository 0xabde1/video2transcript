using System.IO;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace Video2Transcript;

public partial class App : Application
{
    protected override async void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        var args = e.Args;
        try
        {
            // Modes sans interaction, utilisés par l'intégration continue pour
            // vérifier le binaire Windows sans personne devant l'écran.
            if (args.Length >= 2 && args[0] == "--selftest-ui") { await SelfTestUiAsync(args[1]); return; }
            if (args.Length >= 3 && args[0] == "--selftest-grab") { await SelfTestGrabAsync(args[1], args[2]); return; }
            if (args.Length >= 2 && args[0] == "--selftest-update") { await SelfTestUpdateAsync(args[1]); return; }
            if (args.Length >= 3 && args[0] == "--cli")
            {
                await CliAsync(args[1], args[2], args.Length > 3 ? args[3] : null);
                return;
            }
        }
        catch (Exception ex)
        {
            try { File.WriteAllText("selftest-error.txt", ex.ToString()); } catch { /* dossier non inscriptible */ }
            Shutdown(3);
            return;
        }
        new MainWindow().Show();
    }

    /// <summary>Transcrit sans fenêtre : video2transcript.exe --cli source dossier [modèle]</summary>
    private async Task CliAsync(string source, string outDir, string? modelKey)
    {
        ShutdownMode = ShutdownMode.OnExplicitShutdown;
        Directory.CreateDirectory(outDir);
        var log = Path.Combine(outDir, "cli.log");
        var gate = new object();
        void Write(string line) { lock (gate) File.AppendAllText(log, line + Environment.NewLine); }
        var progress = new Progress<Update>(u =>
        {
            if (u.Detail is not null) Write($"[{u.Step}] {u.Detail}");
            if (u.Log is not null) Write($"[{u.Step}] {u.Log}");
        });
        try
        {
            var result = await new Pipeline(progress, CancellationToken.None)
                .RunAsync(source, "", "auto", WhisperModel.Find(modelKey), outDir, null);
            await Task.Delay(200);
            Write($"OK {result.TextPath} | {result.Words} mots | {Fmt.Hms(result.AudioSeconds)}");
            Shutdown(0);
        }
        catch (Exception ex)
        {
            Write("ECHEC " + ex.Message);
            Shutdown(1);
        }
    }

    /// <summary>Ouvre une page dans le navigateur intégré et écrit l'adresse du flux retenu.</summary>
    private async Task SelfTestGrabAsync(string pageUrl, string outFile)
    {
        ShutdownMode = ShutdownMode.OnExplicitShutdown;
        var window = new GrabberWindow(pageUrl);
        _ = Task.Delay(TimeSpan.FromSeconds(90)).ContinueWith(_ => Dispatcher.Invoke(() =>
        {
            if (window.IsVisible) window.Close();
        }));
        await Task.Yield();
        var found = window.ShowDialog() == true && window.Result is not null;
        File.WriteAllText(outFile, found ? window.Result!.Url : "AUCUN FLUX AVEC SON");
        Shutdown(found ? 0 : 2);
    }

    /// <summary>
    /// Cherche une mise à jour (source : V2T_UPDATE_FEED), l'installe sans
    /// redémarrer et écrit le résultat dans un fichier.
    /// </summary>
    private async Task SelfTestUpdateAsync(string outFile)
    {
        ShutdownMode = ShutdownMode.OnExplicitShutdown;
        try
        {
            var info = await Updater.FetchLatestAsync();
            if (info is null)
            {
                File.WriteAllText(outFile, "AUCUNE MISE A JOUR");
                Shutdown(2);
                return;
            }
            await Updater.InstallAsync(info, new Progress<double>(_ => { }), CancellationToken.None);
            File.WriteAllText(outFile, $"OK {Updater.Current.ToString(3)} -> {info.Version.ToString(3)}");
            Shutdown(0);
        }
        catch (Exception ex)
        {
            File.WriteAllText(outFile, "ECHEC " + ex);
            Shutdown(1);
        }
    }

    /// <summary>Capture chaque écran de l'application dans un dossier.</summary>
    private async Task SelfTestUiAsync(string outDir)
    {
        ShutdownMode = ShutdownMode.OnExplicitShutdown;
        Directory.CreateDirectory(outDir);
        var window = new MainWindow(checkForUpdate: false);
        window.Show();
        await Task.Delay(1200);
        Capture(window, Path.Combine(outDir, "1-accueil.png"));
        foreach (var (state, file) in new[]
                 {
                     ("page", "2-page-collee.png"), ("prep", "3-premiere-fois.png"), ("run", "4-en-cours.png"),
                     ("success", "5-termine.png"), ("failure", "6-echec.png"), ("update", "7-mise-a-jour.png"),
                 })
        {
            window.ShowFakeState(state);
            await Task.Delay(500);
            Capture(window, Path.Combine(outDir, file));
            if (state == "page") continue;
        }
        Shutdown(0);
    }

    private static void Capture(Window window, string path)
    {
        var content = (FrameworkElement)window.Content;
        window.UpdateLayout();
        var width = (int)Math.Ceiling(window.ActualWidth);
        var height = (int)Math.Ceiling(content.ActualHeight + content.Margin.Top + content.Margin.Bottom);
        const double scale = 1.5;
        var visual = new DrawingVisual();
        using (var dc = visual.RenderOpen())
        {
            dc.DrawRectangle(window.Background, null, new Rect(0, 0, width, height));
            dc.DrawRectangle(new VisualBrush(content) { Stretch = Stretch.None, AlignmentX = AlignmentX.Left, AlignmentY = AlignmentY.Top },
                null, new Rect(content.Margin.Left, content.Margin.Top, content.ActualWidth, content.ActualHeight));
        }
        var bitmap = new RenderTargetBitmap((int)(width * scale), (int)(height * scale), 96 * scale, 96 * scale, PixelFormats.Pbgra32);
        bitmap.Render(visual);
        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(bitmap));
        using var stream = File.Create(path);
        encoder.Save(stream);
    }
}
