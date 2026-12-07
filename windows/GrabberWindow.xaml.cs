using System.IO;
using System.Windows;
using System.Windows.Media;
using System.Windows.Threading;
using Microsoft.Web.WebView2.Core;

namespace Video2Transcript;

/// <summary>
/// Navigateur intégré : l'utilisateur ouvre la page du cours, se connecte si
/// besoin et lance la vidéo. L'app relève les adresses de flux que la page
/// charge et retient celle qui contient le son.
///
/// Cela ne contourne aucune protection : seuls les flux que la page lit déjà en
/// clair (HLS ou fichier direct, sans DRM) sont repérables et téléchargeables.
/// </summary>
public partial class GrabberWindow : Window
{
    private enum Status { Loading, Waiting, Checking, NoAudio, Found }

    private readonly string _pageUrl;
    private readonly List<string> _candidates = new();
    private readonly HashSet<string> _rejected = new();
    private readonly DispatcherTimer _debounce = new() { Interval = TimeSpan.FromSeconds(2.5) };
    private Status _status = Status.Loading;
    private bool _resolving;
    private bool _finished;

    public GrabResult? Result { get; private set; }

    public GrabberWindow(string pageUrl)
    {
        InitializeComponent();
        _pageUrl = pageUrl;
        // Le lecteur charge ses playlists en rafale : on attend qu'elles soient
        // toutes passées avant de choisir.
        _debounce.Tick += async (_, _) => { _debounce.Stop(); await ResolveAsync(); };
        Loaded += async (_, _) => await StartAsync();
        Closed += (_, _) => { _finished = true; _debounce.Stop(); };
    }

    private async Task StartAsync()
    {
        try
        {
            // Dossier de profil propre à l'app : la connexion y est conservée
            // d'une fois sur l'autre.
            var environment = await CoreWebView2Environment.CreateAsync(null, Paths.WebData);
            await Web.EnsureCoreWebView2Async(environment);
        }
        catch (Exception e)
        {
            MessageBox.Show(this,
                "Le composant d'affichage web (Microsoft Edge WebView2) est introuvable sur ce PC.\n\n" +
                "Installez-le depuis https://go.microsoft.com/fwlink/p/?LinkId=2124703 puis relancez l'application.\n\n" +
                e.Message, "video2transcript", MessageBoxButton.OK, MessageBoxImage.Warning);
            Close();
            return;
        }

        var core = Web.CoreWebView2;
        // La surcharge à trois arguments est nécessaire pour voir aussi les
        // requêtes émises depuis les cadres (iframes), où vivent souvent les lecteurs.
        core.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All,
            CoreWebView2WebResourceRequestSourceKinds.All);
        core.WebResourceRequested += (_, e) => Consider(e.Request.Uri);
        core.NewWindowRequested += (_, e) =>
        {
            // Les liens qui demandent une nouvelle fenêtre s'ouvrent dans la même vue.
            e.Handled = true;
            core.Navigate(e.Uri);
        };
        core.DocumentTitleChanged += (_, _) => PageTitle.Text = core.DocumentTitle;
        core.NavigationCompleted += (_, _) =>
        {
            PageTitle.Text = core.DocumentTitle;
            if (_status == Status.Loading) Set(Status.Waiting);
        };
        core.Navigate(_pageUrl);
    }

    private void Consider(string url)
    {
        if (_finished || !Picker.LooksLikeMedia(url) || _candidates.Contains(url) || _rejected.Contains(url)) return;
        _candidates.Add(url);
        if (_status is Status.Waiting or Status.Loading or Status.NoAudio) Set(Status.Checking);
        _debounce.Stop();
        _debounce.Start();
    }

    private async Task ResolveAsync()
    {
        if (_finished || _resolving) return;
        _resolving = true;
        var pool = _candidates.Where(c => !_rejected.Contains(c)).ToList();
        var core = Web.CoreWebView2;
        var referer = core.Source;
        var title = core.DocumentTitle;

        async Task<string> CookieFor(string url)
        {
            // Le gestionnaire de cookies n'est utilisable que depuis le fil de l'interface.
            return await Dispatcher.InvokeAsync(async () =>
            {
                try
                {
                    var cookies = await core.CookieManager.GetCookiesAsync(url);
                    return string.Join("; ", cookies.Select(c => $"{c.Name}={c.Value}"));
                }
                catch { return ""; }
            }).Task.Unwrap();
        }

        (string Url, string Headers)? found;
        try { found = await Task.Run(() => Picker.PickAsync(pool, referer, CookieFor)); }
        catch { found = null; }

        _resolving = false;
        if (_finished) return;
        if (found is { } hit)
        {
            _finished = true;
            Result = new GrabResult(hit.Url, hit.Headers, title);
            Set(Status.Found);
            await Task.Delay(900);
            try { core.Stop(); core.Navigate("about:blank"); } catch { /* fenêtre en cours de fermeture */ }
            DialogResult = true;
        }
        else
        {
            foreach (var url in pool) _rejected.Add(url);
            Set(Status.NoAudio);
            // De nouvelles adresses ont pu arriver pendant la vérification.
            if (_candidates.Any(c => !_rejected.Contains(c))) await ResolveAsync();
        }
    }

    private void Set(Status status)
    {
        _status = status;
        (StatusTitle.Text, StatusHelp.Text) = status switch
        {
            Status.Loading => ("Chargement de la page…", "Patientez un instant."),
            Status.Waiting => ("Lancez la lecture de la vidéo",
                "Connectez-vous si la page le demande, ouvrez le cours puis appuyez sur lecture. Il n'y a rien d'autre à faire : le son est repéré automatiquement et cette fenêtre se ferme."),
            Status.Checking => ("Vidéo repérée — recherche de la piste son…",
                "Quelques secondes : l'application vérifie quel flux contient le son."),
            Status.NoAudio => ("Vidéo repérée, mais pas encore de son",
                "Laissez la vidéo tourner quelques secondes, ou relancez la lecture."),
            _ => ("Son trouvé — la transcription démarre", "Cette fenêtre va se fermer."),
        };
        StatusBar.Background = status switch
        {
            Status.Found => new SolidColorBrush(Color.FromRgb(0xE6, 0xF2, 0xEA)),
            Status.NoAudio => new SolidColorBrush(Color.FromRgb(0xFB, 0xF0, 0xDC)),
            _ => (Brush)FindResource("BrandSoft"),
        };
    }

    private void OnBack(object sender, RoutedEventArgs e)
    {
        if (Web.CoreWebView2?.CanGoBack == true) Web.CoreWebView2.GoBack();
    }

    private void OnReload(object sender, RoutedEventArgs e) => Web.CoreWebView2?.Reload();

    private void OnCancel(object sender, RoutedEventArgs e) => Close();
}
