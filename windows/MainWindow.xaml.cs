using System.IO;
using System.Diagnostics;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using Microsoft.Win32;
using IOPath = System.IO.Path;

namespace Video2Transcript;

public partial class MainWindow : Window
{
    private enum Kind { Empty, Page, YouTube, Stream, Media, Text, Missing }
    private enum StepState { Pending, Running, Done, Failed }

    private sealed class StepRow
    {
        public required string Title;
        public required string Explanation;
        public required FrameworkElement Container;
        public required Border Dot;
        public required TextBlock Glyph;
        public required TextBlock TitleText;
        public required TextBlock StateText;
        public required TextBlock Detail;
        public required ProgressBar Bar;
        public required Rectangle Line;
        public StepState State = StepState.Pending;
        public double? Fraction;
        public DateTime? StartedAt;
        public double Weight;
    }

    private sealed class Settings
    {
        public string Lang { get; set; } = "fr";
        public string Model { get; set; } = WhisperModel.All[0].Key;
        public string OutDir { get; set; } =
            IOPath.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "Transcriptions");
    }

    private static readonly (string Code, string Label)[] Languages =
    {
        ("fr", "Français"), ("en", "Anglais"), ("ar", "Arabe"), ("es", "Espagnol"),
        ("de", "Allemand"), ("auto", "Détection automatique"),
    };

    private static readonly string[] MediaExtensions =
        { ".m3u8", ".mp4", ".m4a", ".mp3", ".m4v", ".mov", ".webm", ".aac", ".ogg", ".wav", ".mkv", ".flac" };

    private readonly string _settingsPath = IOPath.Combine(Paths.Data, "settings.json");
    private readonly DispatcherTimer _clock = new() { Interval = TimeSpan.FromSeconds(1) };
    private readonly List<StepRow> _steps = new();
    private Settings _settings = new();
    private CancellationTokenSource? _cts;
    private DateTime _startedAt;
    private DateTime? _finishedAt;
    private double _progress;
    private double _audioDone;
    private double? _audioTotal;
    private int _current = -1;
    private PipelineResult? _result;
    private (string Source, string Headers, string? Name)? _lastRun;
    private UpdateInfo? _update;
    private bool _updateFailed;
    private bool _updating;

    /// <param name="checkForUpdate">Faux pour les autotests : pas d'accès réseau au lancement.</param>
    public MainWindow(bool checkForUpdate = true)
    {
        InitializeComponent();
        LoadSettings();
        foreach (var (_, label) in Languages) LangBox.Items.Add(label);
        LangBox.SelectedIndex = Math.Max(0, Array.FindIndex(Languages, l => l.Code == _settings.Lang));
        foreach (var model in WhisperModel.All) ModelBox.Items.Add(model.Label);
        ModelBox.SelectedIndex = Math.Max(0, Array.FindIndex(WhisperModel.All, m => m.Key == _settings.Model));
        OutDirText.Text = _settings.OutDir;
        BuildTimeline();
        _clock.Tick += (_, _) => RenderMetrics();
        RefreshSource();
        if (checkForUpdate) Loaded += async (_, _) =>
        {
            _ = Updater.CleanupAsync();
            if (await Updater.CheckAsync() is { } info) ShowUpdate(info);
        };
    }

    // ------------------------------------------------------------ mise à jour

    private void ShowUpdate(UpdateInfo info)
    {
        _update = info;
        _updateFailed = false;
        UpdateTitle.Text = $"La version {info.Version.ToString(3)} est disponible";
        UpdateDetail.Text = $"Vous utilisez la version {Updater.Current.ToString(3)}. " +
                            "L'installation se fait ici, puis l'application redémarre.";
        UpdateButton.Content = "Mettre à jour";
        UpdateButton.IsEnabled = true;
        UpdateBar.Visibility = Visibility.Collapsed;
        UpdateBanner.Visibility = Visibility.Visible;
    }

    private async void OnUpdateClick(object sender, RoutedEventArgs e)
    {
        if (_update is not { } info) return;
        if (_updateFailed || !Updater.CanWriteAppFolder())
        {
            // Dossier protégé ou échec : reste le téléchargement à la main.
            try { Process.Start(new ProcessStartInfo(Updater.ReleasesPage) { UseShellExecute = true }); }
            catch { /* aucun navigateur */ }
            return;
        }
        _updating = true;
        UpdateButton.IsEnabled = false;
        StartButton.IsEnabled = false;
        UpdateTitle.Text = $"Téléchargement de la version {info.Version.ToString(3)}…";
        UpdateDetail.Text = "L'application redémarrera toute seule.";
        UpdateBar.Value = 0;
        UpdateBar.Visibility = Visibility.Visible;
        try
        {
            var progress = new Progress<double>(f =>
            {
                UpdateBar.Value = f;
                if (f >= 1) UpdateTitle.Text = "Installation de la mise à jour…";
            });
            await Updater.InstallAsync(info, progress, CancellationToken.None);
            Updater.Restart();
            Application.Current.Shutdown();
        }
        catch (Exception ex)
        {
            _updateFailed = true;
            _updating = false;
            UpdateBar.Visibility = Visibility.Collapsed;
            UpdateTitle.Text = "La mise à jour n'a pas pu s'installer";
            UpdateDetail.Text = $"Rien n'a été modifié ({ex.Message}). Vous pouvez la télécharger à la main.";
            UpdateButton.Content = "Page de téléchargement";
            UpdateButton.IsEnabled = true;
            RefreshSource();
        }
    }

    // ------------------------------------------------------------ réglages

    private void LoadSettings()
    {
        try
        {
            if (File.Exists(_settingsPath))
                _settings = JsonSerializer.Deserialize<Settings>(File.ReadAllText(_settingsPath)) ?? new Settings();
        }
        catch { _settings = new Settings(); }
    }

    private void SaveSettings()
    {
        _settings.Lang = Languages[Math.Max(0, LangBox.SelectedIndex)].Code;
        _settings.Model = WhisperModel.All[Math.Max(0, ModelBox.SelectedIndex)].Key;
        try
        {
            Directory.CreateDirectory(Paths.Data);
            File.WriteAllText(_settingsPath, JsonSerializer.Serialize(_settings));
        }
        catch { /* réglages non enregistrés : sans gravité */ }
    }

    // ------------------------------------------------------------ source

    private string CleanSource => SourceBox.Text.Trim().Trim('"');

    private Kind SourceKind()
    {
        var s = CleanSource;
        if (s.Length == 0) return Kind.Empty;
        if (s.StartsWith("http://", StringComparison.OrdinalIgnoreCase) ||
            s.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
        {
            // Un lien qui ne pointe pas sur un fichier média est une page web :
            // elle s'ouvre dans l'app, qui y repère le son.
            if (!Uri.TryCreate(s, UriKind.Absolute, out var uri)) return Kind.Missing;
            if (YouTube.IsVideo(s)) return Kind.YouTube;
            var ext = IOPath.GetExtension(uri.AbsolutePath).ToLowerInvariant();
            return MediaExtensions.Contains(ext) ? Kind.Stream : Kind.Page;
        }
        if (!File.Exists(s)) return Kind.Missing;
        return s.EndsWith(".txt", StringComparison.OrdinalIgnoreCase) ? Kind.Text : Kind.Media;
    }

    private void RefreshSource()
    {
        var kind = SourceKind();
        (HintText.Text, var brush) = kind switch
        {
            Kind.Empty => ("Copiez l'adresse dans la barre du navigateur, là où vous regardez le cours, puis collez-la ici.", "Muted"),
            Kind.Page => ("Page web : elle va s'ouvrir ici. Lancez la vidéo, le son sera repéré tout seul.", "Good"),
            Kind.YouTube => ("Vidéo YouTube reconnue : le son sera téléchargé puis transcrit en entier.", "Good"),
            Kind.Stream => ("Lien reconnu : le son sera téléchargé puis transcrit en entier.", "Good"),
            Kind.Media => ("Fichier reconnu : le son sera extrait puis transcrit en entier.", "Good"),
            Kind.Text => ("Ce fichier est déjà du texte : il n'y a rien à transcrire.", "Warn"),
            _ => ("Fichier introuvable à cet emplacement.", "Warn"),
        };
        HintText.Foreground = (Brush)FindResource(brush);
        StartButton.Content = kind == Kind.Page ? "Ouvrir la page" : "Transcrire";
        StartButton.IsEnabled = !_updating && kind is (Kind.Page or Kind.YouTube or Kind.Stream or Kind.Media);
    }

    private void OnSourceChanged(object sender, TextChangedEventArgs e) => RefreshSource();

    private void OnPaste(object sender, RoutedEventArgs e)
    {
        if (Clipboard.ContainsText()) SourceBox.Text = Clipboard.GetText().Trim();
    }

    private void OnChooseFile(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFileDialog
        {
            Title = "Choisir un enregistrement",
            Filter = "Audio et vidéo|*.mp4;*.m4a;*.mp3;*.m4v;*.mov;*.webm;*.aac;*.ogg;*.wav;*.mkv;*.flac|Tous les fichiers|*.*",
        };
        if (dialog.ShowDialog(this) == true) SourceBox.Text = dialog.FileName;
    }

    private void OnChooseFolder(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFolderDialog { Title = "Dossier où enregistrer les transcriptions" };
        if (dialog.ShowDialog(this) != true) return;
        _settings.OutDir = dialog.FolderName;
        OutDirText.Text = dialog.FolderName;
        SaveSettings();
    }

    private void OnDragOver(object sender, DragEventArgs e)
    {
        e.Effects = e.Data.GetDataPresent(DataFormats.FileDrop) || e.Data.GetDataPresent(DataFormats.Text)
            ? DragDropEffects.Copy : DragDropEffects.None;
        e.Handled = true;
    }

    private void OnDrop(object sender, DragEventArgs e)
    {
        if (e.Data.GetData(DataFormats.FileDrop) is string[] { Length: > 0 } files) SourceBox.Text = files[0];
        else if (e.Data.GetData(DataFormats.Text) is string text) SourceBox.Text = text.Trim();
    }

    // ------------------------------------------------------------ lancement

    private void OnStart(object sender, RoutedEventArgs e)
    {
        SaveSettings();
        switch (SourceKind())
        {
            case Kind.Page:
                var grabber = new GrabberWindow(CleanSource) { Owner = this };
                if (grabber.ShowDialog() == true && grabber.Result is { } found)
                    _ = RunAsync(found.Url, found.Headers, found.Title);
                break;
            case Kind.YouTube or Kind.Stream or Kind.Media:
                _ = RunAsync(CleanSource, "", null);
                break;
        }
    }

    private void OnRetry(object sender, RoutedEventArgs e)
    {
        if (_lastRun is { } last) _ = RunAsync(last.Source, last.Headers, last.Name);
    }

    private async Task RunAsync(string source, string headers, string? name)
    {
        _lastRun = (source, headers, name);
        var model = WhisperModel.Find(_settings.Model);
        ResetRun(needsModel: !Pipeline.ModelPresent(model));
        _cts = new CancellationTokenSource();
        var progress = new Progress<Update>(OnUpdate);
        try
        {
            var pipeline = new Pipeline(progress, _cts.Token);
            _result = await pipeline.RunAsync(source, headers, _settings.Lang, model, _settings.OutDir, name);
            await Task.Delay(150);   // laisse arriver les dernières mises à jour de progression
            Succeed();
        }
        catch (OperationCanceledException)
        {
            Fail("Transcription arrêtée à votre demande. Aucun fichier n'a été écrit.", sound: false);
        }
        catch (PipelineException e) { Fail(e.Message); }
        catch (Exception e) { Fail("Erreur inattendue : " + e.Message); }
    }

    private void OnStop(object sender, RoutedEventArgs e)
    {
        var answer = MessageBox.Show(this,
            "Arrêter la transcription ?\n\nIl n'y a pas de reprise : une nouvelle transcription repartira du début de l'enregistrement.",
            "video2transcript", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No);
        if (answer == MessageBoxResult.Yes) _cts?.Cancel();
    }

    private void OnBack(object sender, RoutedEventArgs e)
    {
        if (_result is not null) SourceBox.Text = "";
        RunPanel.Visibility = Visibility.Collapsed;
        ComposePanel.Visibility = Visibility.Visible;
        RefreshSource();
    }

    // ------------------------------------------------------------ état du traitement

    private void BuildTimeline()
    {
        var defs = new (string Title, string Explanation)[]
        {
            ("Préparation (première utilisation)",
                "Téléchargement du modèle de reconnaissance vocale. Il est conservé sur ce PC : les prochaines transcriptions démarreront tout de suite."),
            ("Récupération du son",
                "Le son du cours est téléchargé (ou extrait du fichier) et préparé pour la transcription. L'image n'est pas récupérée : seul le son sert."),
            ("Transcription",
                "Whisper écoute l'enregistrement du début à la fin et le met par écrit, directement sur ce PC : rien n'est envoyé sur internet. C'est l'étape la plus longue ; sa durée dépend de la puissance du processeur."),
        };
        foreach (var (title, explanation) in defs)
        {
            var glyph = new TextBlock
            {
                FontFamily = new FontFamily("Segoe MDL2 Assets"), FontSize = 11, Foreground = Brushes.White,
                HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
            };
            var dot = new Border { Width = 24, Height = 24, CornerRadius = new CornerRadius(12), Child = glyph };
            var line = new Rectangle { Width = 2, MinHeight = 22, Margin = new Thickness(0, 2, 0, 2) };
            var rail = new DockPanel { Width = 24, LastChildFill = true };
            DockPanel.SetDock(dot, Dock.Top);
            rail.Children.Add(dot);
            rail.Children.Add(line);

            var titleText = new TextBlock { Text = title, FontSize = 14 };
            var stateText = new TextBlock { FontSize = 12, Foreground = (Brush)FindResource("Muted") };
            var head = new DockPanel();
            DockPanel.SetDock(stateText, Dock.Right);
            head.Children.Add(stateText);
            head.Children.Add(titleText);
            var detail = new TextBlock { Foreground = (Brush)FindResource("Muted"), Margin = new Thickness(0, 3, 0, 0) };
            var bar = new ProgressBar { Style = (Style)FindResource("Bar"), Height = 5, Margin = new Thickness(0, 6, 0, 0) };
            var body = new StackPanel { Margin = new Thickness(14, 2, 0, 14) };
            body.Children.Add(head);
            body.Children.Add(detail);
            body.Children.Add(bar);

            var row = new DockPanel();
            DockPanel.SetDock(rail, Dock.Left);
            row.Children.Add(rail);
            row.Children.Add(body);
            Timeline.Children.Add(row);
            _steps.Add(new StepRow
            {
                Title = title, Explanation = explanation, Container = row, Dot = dot, Glyph = glyph,
                TitleText = titleText, StateText = stateText, Detail = detail, Bar = bar, Line = line,
            });
        }
        // La dernière étape n'a pas de trait vers une suivante.
        _steps[^1].Line.Visibility = Visibility.Collapsed;
    }

    private void ResetRun(bool needsModel)
    {
        _result = null;
        _progress = 0;
        _audioDone = 0;
        _audioTotal = null;
        _current = -1;
        _startedAt = DateTime.Now;
        _finishedAt = null;
        var weights = needsModel ? new[] { 0.20, 0.10, 0.70 } : new[] { 0.0, 0.15, 0.85 };
        for (var i = 0; i < _steps.Count; i++)
        {
            var step = _steps[i];
            step.State = StepState.Pending;
            step.Fraction = null;
            step.StartedAt = null;
            step.Weight = weights[i];
            step.Detail.Text = "";
        }
        _steps[0].Container.Visibility = needsModel ? Visibility.Visible : Visibility.Collapsed;
        LogBox.Text = "";
        ComposePanel.Visibility = Visibility.Collapsed;
        RunPanel.Visibility = Visibility.Visible;
        ProgressCard.Visibility = Visibility.Visible;
        SuccessCard.Visibility = Visibility.Collapsed;
        FailureCard.Visibility = Visibility.Collapsed;
        StopButton.Visibility = Visibility.Visible;
        BackButton.Visibility = Visibility.Collapsed;
        RetryButton.Visibility = Visibility.Collapsed;
        CopyButton.Content = "Copier le texte";
        _clock.Start();
        Render();
    }

    private void OnUpdate(Update u)
    {
        if (_finishedAt is not null) return;
        if (u.Log is not null) AppendLog(u.Log);
        var step = _steps[u.Step];
        if (u.StepDone)
        {
            step.State = StepState.Done;
            step.Fraction = 1;
        }
        else if (step.State == StepState.Pending)
        {
            foreach (var previous in _steps.Where(s => s.State == StepState.Running)) previous.State = StepState.Done;
            step.State = StepState.Running;
            step.StartedAt = DateTime.Now;
            _current = u.Step;
            _audioDone = 0;
        }
        if (u.Fraction is { } f && !u.StepDone) step.Fraction = f;
        if (u.Detail is not null)
        {
            step.Detail.Text = u.Detail;
            if (u.StepDone) AppendLog(u.Detail);
        }
        if (u.AudioDone is { } done) _audioDone = done;
        if (u.AudioTotal is { } total) _audioTotal = total;

        var value = _steps.Sum(s => s.State switch
        {
            StepState.Done => s.Weight,
            StepState.Running => s.Weight * (s.Fraction ?? 0),
            _ => 0,
        });
        // La barre ne recule jamais.
        _progress = Math.Max(_progress, Math.Min(0.99, value));
        Render();
    }

    private void Succeed()
    {
        _finishedAt = DateTime.Now;
        _clock.Stop();
        _progress = 1;
        foreach (var step in _steps) step.State = StepState.Done;
        Render();
        var r = _result!;
        SuccessSummary.Text =
            $"{Fmt.Hms(r.AudioSeconds)} d'audio transcrites en entier · {Fmt.Grouped(r.Words)} mots · en {Fmt.Duration((_finishedAt.Value - _startedAt).TotalSeconds)}";
        ResultName.Text = IOPath.GetFileName(r.TextPath);
        ResultDir.Text = IOPath.GetDirectoryName(r.TextPath);
        ProgressCard.Visibility = Visibility.Collapsed;
        SuccessCard.Visibility = Visibility.Visible;
        StopButton.Visibility = Visibility.Collapsed;
        BackButton.Content = "Nouvelle transcription";
        BackButton.Visibility = Visibility.Visible;
        System.Media.SystemSounds.Asterisk.Play();
        FlashIfInBackground();
    }

    private void Fail(string message, bool sound = true)
    {
        _finishedAt = DateTime.Now;
        _clock.Stop();
        var failed = _steps.FirstOrDefault(s => s.State == StepState.Running);
        if (failed is not null) failed.State = StepState.Failed;
        Render();
        FailureTitle.Text = failed is null
            ? "La transcription n'a pas abouti"
            : "Arrêt pendant : " + failed.Title.ToLowerInvariant();
        FailureMessage.Text = message;
        AppendLog("Erreur : " + message);
        ProgressCard.Visibility = Visibility.Collapsed;
        FailureCard.Visibility = Visibility.Visible;
        StopButton.Visibility = Visibility.Collapsed;
        BackButton.Content = "Retour";
        BackButton.Visibility = Visibility.Visible;
        RetryButton.Visibility = Visibility.Visible;
        if (sound) System.Media.SystemSounds.Hand.Play();
        FlashIfInBackground();
    }

    private void FlashIfInBackground()
    {
        if (!IsActive) TaskbarItemInfo = new System.Windows.Shell.TaskbarItemInfo
        {
            ProgressState = System.Windows.Shell.TaskbarItemProgressState.None,
        };
        if (WindowState == WindowState.Minimized) WindowState = WindowState.Normal;
    }

    // ------------------------------------------------------------ affichage

    private void Render()
    {
        var visible = _steps.Where(s => s.Container.Visibility == Visibility.Visible).ToList();
        if (_current >= 0)
        {
            var step = _steps[_current];
            StepCounter.Text = $"ÉTAPE {visible.IndexOf(step) + 1} SUR {visible.Count}";
            StepTitle.Text = step.Title;
            Explanation.Text = step.Explanation;
        }
        else
        {
            StepCounter.Text = "DÉMARRAGE";
            StepTitle.Text = "Préparation";
            Explanation.Text = "Vérification des composants et de la source.";
        }
        PercentText.Text = $"{(int)Math.Round(_progress * 100)} %";
        MainBar.Value = _progress;

        foreach (var step in _steps)
        {
            var (fill, glyph, label) = step.State switch
            {
                StepState.Running => ((Brush)FindResource("Brand"), "\uE768", "En cours"),
                StepState.Done => ((Brush)FindResource("Good"), "\uE73E", "Terminé"),
                StepState.Failed => ((Brush)FindResource("Warn"), "\uE783", "Interrompu"),
                _ => (new SolidColorBrush(Color.FromRgb(0xD5, 0xCE, 0xC3)), "", "À venir"),
            };
            step.Dot.Background = fill;
            step.Glyph.Text = glyph;
            step.StateText.Text = label;
            step.TitleText.FontWeight = step.State == StepState.Running ? FontWeights.SemiBold : FontWeights.Normal;
            step.TitleText.Foreground = (Brush)FindResource(step.State == StepState.Pending ? "Muted" : "Ink");
            step.Detail.Visibility = step.Detail.Text.Length > 0 && step.State != StepState.Pending
                ? Visibility.Visible : Visibility.Collapsed;
            step.Bar.Visibility = step.State == StepState.Running && step.Fraction is not null
                ? Visibility.Visible : Visibility.Collapsed;
            step.Bar.Value = step.Fraction ?? 0;
            step.Line.Fill = step.State == StepState.Done
                ? new SolidColorBrush(Color.FromArgb(0x80, 0x2E, 0x7D, 0x4F))
                : new SolidColorBrush(Color.FromArgb(0x22, 0, 0, 0));
        }
        RenderMetrics();
    }

    private void RenderMetrics()
    {
        var end = _finishedAt ?? DateTime.Now;
        MetricElapsed.Text = Fmt.Duration((end - _startedAt).TotalSeconds);
        MetricDone.Text = _current >= 1 ? Fmt.Hms(_audioDone) : "—";
        MetricTotal.Text = _audioTotal is { } total ? Fmt.Hms(total) : "—";

        // Temps restant calculé sur la vitesse réellement mesurée, arrondi à
        // 10 s : une estimation à la seconde près serait trompeuse.
        var remaining = "calcul…";
        if (_current >= 0 && _steps[_current] is { State: StepState.Running, Fraction: { } f, StartedAt: { } t0 } &&
            f is > 0.04 and < 1)
        {
            var spent = (DateTime.Now - t0).TotalSeconds;
            if (spent > 8) remaining = "≈ " + Fmt.Duration(Math.Ceiling(spent * (1 - f) / f / 10) * 10);
        }
        MetricRemaining.Text = remaining;
    }

    private void AppendLog(string line)
    {
        LogBox.AppendText(line + Environment.NewLine);
        LogBox.ScrollToEnd();
    }

    private void OnToggleLog(object sender, RoutedEventArgs e)
    {
        var show = LogBox.Visibility != Visibility.Visible;
        LogBox.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
        LogToggle.Content = show ? "Masquer le journal" : "Afficher le journal";
    }

    // ------------------------------------------------------------ résultat

    private void OnOpenResult(object sender, RoutedEventArgs e)
    {
        if (_result is null) return;
        try { Process.Start(new ProcessStartInfo(_result.TextPath) { UseShellExecute = true }); }
        catch { /* aucune application associée */ }
    }

    private void OnRevealResult(object sender, RoutedEventArgs e)
    {
        if (_result is null) return;
        try { Process.Start("explorer.exe", $"/select,\"{_result.TextPath}\""); }
        catch { /* explorateur indisponible */ }
    }

    private void OnCopyResult(object sender, RoutedEventArgs e)
    {
        if (_result is null) return;
        try
        {
            Clipboard.SetText(File.ReadAllText(_result.TextPath));
            CopyButton.Content = "Texte copié";
        }
        catch { /* presse-papiers occupé */ }
    }

    // ------------------------------------------------------------ autotest (--selftest-ui)

    /// <summary>Met la fenêtre dans un état donné, sans rien exécuter, pour capture d'écran.</summary>
    public void ShowFakeState(string state)
    {
        if (state == "page")
        {
            SourceBox.Text = "https://cours.exemple.org/video/lecon-4";
            return;
        }
        if (state == "update")
        {
            RunPanel.Visibility = Visibility.Collapsed;
            ComposePanel.Visibility = Visibility.Visible;
            SourceBox.Text = "https://www.youtube.com/watch?v=XXXXXXXXXXX";
            ShowUpdate(new UpdateInfo(new Version(9, 9, 0), Updater.ReleasesPage, null));
            return;
        }
        ResetRun(needsModel: state == "prep");
        _clock.Stop();
        _startedAt = DateTime.Now.AddSeconds(-312);
        if (state == "prep")
        {
            OnUpdate(new Update(0, 0.42, "Modèle : 650 Mo téléchargés sur 1549 Mo"));
            return;
        }
        OnUpdate(new Update(1, 1, "2:09:45 de son récupérées", 7785, 7785, StepDone: true));
        OnUpdate(new Update(2, 0.37, "0:48:02 d'audio transcrites sur 2:09:45", 2882, 7785));
        _steps[2].StartedAt = DateTime.Now.AddSeconds(-290);
        RenderMetrics();
        if (state == "success")
        {
            _result = new PipelineResult(@"C:\Users\Camille\Documents\Transcriptions\Leçon 4.txt", 19910, 7785);
            Succeed();
        }
        else if (state == "failure")
        {
            Fail("Le téléchargement ou l'extraction du son a échoué : connexion interrompue.", sound: false);
        }
    }
}
