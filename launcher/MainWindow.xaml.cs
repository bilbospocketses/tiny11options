using System;
using System.IO;
using System.Windows;
using Microsoft.Web.WebView2.Core;
using Tiny11Options.Launcher.Extraction;
using Tiny11Options.Launcher.Gui;
using Tiny11Options.Launcher.Gui.Bridge;
using Tiny11Options.Launcher.Gui.Handlers;
using Tiny11Options.Launcher.Gui.Settings;
using Tiny11Options.Launcher.Gui.Subprocess;
using Tiny11Options.Launcher.Gui.Theme;
using Tiny11Options.Launcher.Gui.Updates;

namespace Tiny11Options.Launcher;

public partial class MainWindow : Window
{
    // GitHub repo URL Velopack queries for update manifests. Velopack's GithubSource
    // ctor calls new Uri(repoUrl) and enforces Host == "github.com" — must be a full
    // https URL, NOT a "owner/repo" slug.
    private const string GithubRepoForUpdates = "https://github.com/bilbospocketses/tiny11options";

    private string? _uiCacheDir;
    private string? _resourcesDir;
    private readonly UserSettings _settings;
    private Bridge? _bridge;
    private UpdateNotifier? _updateNotifier;
    private CloseGuard? _closeGuard;

    public MainWindow()
    {
        // Theme handling is JS-owned (localStorage 'tiny11-theme' in
        // ui/app.js + CSS data-theme attribute). C# does not coordinate.
        // _settings.Theme field is retained for back-compat with old
        // settings.json files but no longer consumed.
        _settings = UserSettings.Load();
        InitializeComponent();
        // A size from a larger monitor would put the title-bar buttons off the screen.
        _settings.FitTo((int)SystemParameters.WorkArea.Width, (int)SystemParameters.WorkArea.Height);
        Width = _settings.WindowWidth;
        Height = _settings.WindowHeight;

        Closing += (_, e) =>
        {
            if (_closeGuard is { } guard && !guard.MayClose())
            {
                e.Cancel = true;
                return;
            }
            _settings.WindowWidth = (int)Width;
            _settings.WindowHeight = (int)Height;
            try { _settings.Save(); }
            catch { /* a settings file that cannot be written must not keep the window open */ }
        };

        // Apply an initial title-bar theme based on the system setting BEFORE JS boots.
        // JS will report the actual in-app theme via the `theme-changed` bridge message
        // a moment after WebView2 finishes navigating (~200ms); the system-theme guess
        // bridges the gap so the window doesn't briefly show a default-light title bar
        // on a dark-mode system.
        Loaded += (_, _) => TitleBarThemeApplier.Apply(this, TitleBarThemeApplier.IsSystemDark());
        Loaded += async (_, _) => await InitializeWebViewAsync();
    }

    private async System.Threading.Tasks.Task InitializeWebViewAsync()
    {
        try
        {
            (_uiCacheDir, _resourcesDir) = await System.Threading.Tasks.Task.Run(
                () => (ProtectedResources.ExtractPage(), ProtectedResources.ExtractScripts()));

            var userDataDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "tiny11options", "webview2-userdata");
            Directory.CreateDirectory(userDataDir);

            var env = await CoreWebView2Environment.CreateAsync(null, userDataDir);
            await WebView.EnsureCoreWebView2Async(env);

            WebView.CoreWebView2.SetVirtualHostNameToFolderMapping(
                AppPage.Host,
                _uiCacheDir,
                CoreWebView2HostResourceAccessKind.Allow);

            WebView.CoreWebView2.Settings.IsWebMessageEnabled = true;
            LockToAppPage();

            (_bridge, _updateNotifier) = BuildBridge();
            _bridge.MessageToJs += SendJsonToJs;
            WebView.CoreWebView2.WebMessageReceived += async (_, e) =>
            {
                // JS calls window.chrome.webview.postMessage(<object>) — WebMessageAsJson
                // gives us the serialized JSON. TryGetWebMessageAsString throws if the JS
                // side didn't pre-stringify, which it doesn't. JS passing the object is
                // idiomatic and round-trips cleanly through WebView2's serializer.
                //
                // Outer try/catch: Bridge.DispatchJsonAsync wraps handler dispatch errors
                // internally and returns a handler-error JSON, but anything thrown OUTSIDE
                // that path (Serialize failures inside SendToJs, MessageToJs subscriber
                // throws, WebView2 disposal mid-dispatch) would land here as an unobserved
                // event-handler exception. Surfacing it to JS as handler-error keeps the
                // failure visible instead of disappearing into the WebView2 event pump.
                try
                {
                    if (!AppPage.IsAppUrl(e.Source)) return;
                    string json;
                    try { json = e.WebMessageAsJson; }
                    catch { return; }
                    if (string.IsNullOrEmpty(json)) return;
                    var resp = await _bridge.DispatchJsonAsync(json);
                    if (!string.IsNullOrEmpty(resp)) SendJsonToJs(resp);
                }
                catch (Exception ex)
                {
                    var errJson = System.Text.Json.JsonSerializer.Serialize(new BridgeMessage
                    {
                        Type = "handler-error",
                        Payload = new System.Text.Json.Nodes.JsonObject
                        {
                            ["message"] = $"WebMessageReceived top-level: {ex.GetType().Name}: {ex.Message}",
                        },
                    });
                    SendJsonToJs(errJson);
                }
            };

            // PORTED: Tiny11.WebView2.psm1:173-175 — inject the catalog as a
            // document-created script so window.__tinyCatalog is set before any
            // page script runs. Without this, ui/app.js:68 reads undefined into
            // state.catalog and Step 2 throws on state.catalog.items the moment
            // the user clicks Next. Must fire BEFORE WebView.Source = navigation.
            var catalogPath = Path.Combine(_resourcesDir!, "catalog", "catalog.json");
            var catalogJson = await File.ReadAllTextAsync(catalogPath);
            await WebView.CoreWebView2.AddScriptToExecuteOnDocumentCreatedAsync(
                $"window.__tinyCatalog = {catalogJson};");

            // Inject the app version alongside the catalog so ui/app.js can render
            // it into the footer without a JS<->C# round-trip. Source of truth is
            // csproj <Version> via Assembly.GetExecutingAssembly() — bumping the
            // csproj element per release updates the UI footer automatically with
            // no manual sync step (verified by AppVersionTests).
            var appVersionJs = System.Text.Json.JsonSerializer.Serialize(
                Tiny11Options.Launcher.Gui.AppVersion.Current());
            await WebView.CoreWebView2.AddScriptToExecuteOnDocumentCreatedAsync(
                $"window.__appVersion = {appVersionJs};");

            // The paths the user starts with (see AutoScratchPath). They fill the
            // required fields on Step 1, so no typing is needed. The ISO's folder
            // goes in separately, because the page picks the file name by mode.
            var autoScratchPathJs = System.Text.Json.JsonSerializer.Serialize(
                Tiny11Options.Launcher.Gui.AutoScratchPath.Generate());
            await WebView.CoreWebView2.AddScriptToExecuteOnDocumentCreatedAsync(
                $"window.__autoScratchPath = {autoScratchPathJs};");
            var defaultOutputFolderJs = System.Text.Json.JsonSerializer.Serialize(
                Tiny11Options.Launcher.Gui.AutoScratchPath.DefaultOutputFolder());
            await WebView.CoreWebView2.AddScriptToExecuteOnDocumentCreatedAsync(
                $"window.__defaultOutputFolder = {defaultOutputFolderJs};");

            // The version keeps WebView2's cache from serving the previous version's page (see ui/index.html).
            WebView.Source = new Uri($"http://{AppPage.Host}/index.html?v={AppVersion.UrlQueryValue()}");
            // No post-navigation update-check fire here — JS sends `request-update-check`
            // on its DOMContentLoaded, UpdateHandlers receives that and triggers
            // _updateNotifier.CheckAsync. JS-initiated handshake guarantees the JS-side
            // chrome.webview message listener is registered before update-available
            // is posted. Avoids the WebView2 race where PostWebMessageAsString lands
            // before addEventListener is wired.
        }
        catch (Exception ex) when (ex is not WebView2RuntimeNotFoundException)
        {
            MessageBox.Show(
                $"tiny11options could not start.\n\n{ex.Message}",
                "tiny11options",
                MessageBoxButton.OK,
                MessageBoxImage.Error);
            Close();
        }
        catch (WebView2RuntimeNotFoundException ex)
        {
            MessageBox.Show(
                $"WebView2 Runtime is required but could not be initialized.\n\n{ex.Message}\n\n" +
                "Install from https://developer.microsoft.com/microsoft-edge/webview2/",
                "tiny11options",
                MessageBoxButton.OK,
                MessageBoxImage.Error);
            Close();
        }
    }

    /// The page can start elevated scripts, and its state is the only way to follow and cancel a build. So nothing else may
    /// be loaded in its place, by a dropped file or a link, and it may not be reloaded.
    private void LockToAppPage()
    {
        var core = WebView.CoreWebView2;
        core.Settings.AreBrowserAcceleratorKeysEnabled = false;  // F5, Ctrl+R; copy, paste and undo keep working
        core.Settings.AreDevToolsEnabled = false;
        WebView.AllowExternalDrop = false;
        core.NavigationStarting += (_, e) => e.Cancel = !AppPage.IsAppUrl(e.Uri);
        core.NewWindowRequested += (_, e) => e.Handled = true;
        core.ContextMenuRequested += (_, e) =>
        {
            for (var i = e.MenuItems.Count - 1; i >= 0; i--)
                if (!AppPage.KeepsMenuItem(e.MenuItems[i].Name)) e.MenuItems.RemoveAt(i);
            if (e.MenuItems.Count == 0) e.Handled = true;
        };
    }

    private void SendJsonToJs(string json)
    {
        // The WebView field is a generated XAML name pointing at a WPF DependencyObject.
        // Touching .CoreWebView2 here is a property access on the DependencyObject which
        // checks thread affinity and throws "The calling thread cannot access this object
        // because a different thread owns it" when called from any non-UI thread (e.g.
        // BuildHandlers' stdout forwarder Task.Run, UpdateNotifier's old async push path,
        // etc). Move the entire property+method-call chain INSIDE Dispatcher.Invoke so
        // the marshal happens before we dereference the DependencyObject.
        Dispatcher.Invoke(() =>
        {
            if (WebView?.CoreWebView2 is null) return;
            WebView.CoreWebView2.PostWebMessageAsString(json);
        });
    }

    private bool AskToCancelBuild() => MessageBox.Show(
        this,
        "A build is running. Cancel it and close?",
        "tiny11options",
        MessageBoxButton.YesNo,
        MessageBoxImage.Warning,
        MessageBoxResult.No) == MessageBoxResult.Yes;

    private (Bridge bridge, UpdateNotifier notifier) BuildBridge()
    {
        // Construct empty Bridge first so handlers that need a Bridge reference
        // (BuildHandlers, UpdateNotifier) can capture it.
        var bridge = new Bridge(Array.Empty<IBridgeHandler>());

        var notifier = new UpdateNotifier(
            new VelopackUpdateSource(GithubRepoForUpdates));

        var pwshRunner = new PwshRunner();
        var gate = new ActivityGate();

        bridge.Register(new BrowseHandlers(new WpfFilePicker(), _settings));
        bridge.Register(new ProfileHandlers(_settings, pwshRunner, _resourcesDir!));
        bridge.Register(new WindowHandlers());
        // theme-changed routes here from JS initTheme() + theme-toggle click; applies
        // DWMWA_USE_IMMERSIVE_DARK_MODE to the title bar. Distinct from the old
        // ThemeHandlers (deleted 2026-05-08, audit A8) that owned theme state in C#.
        // Callback marshals to UI thread before touching the window handle.
        bridge.Register(new TitleBarThemeHandlers(isDark =>
            Dispatcher.Invoke(() => TitleBarThemeApplier.Apply(this, isDark))));
        // SelectionHandlers + reconcile-selections type intentionally not
        // registered — JS does its own client-side reconcile() at app.js:249
        // mirroring Tiny11.Selections.psm1 skip-cascade semantics. C# handler
        // was scaffolded with inverted (apply-cascade) semantics and never
        // wired from JS. Audit 2026-05-08 confirmed dead code; deleted.
        bridge.Register(new IsoHandlers(pwshRunner, _resourcesDir!));
        bridge.Register(new PathValidationHandlers());
        // ThemeHandlers + apply-theme/get-theme types intentionally not
        // registered — JS owns theme via localStorage. Audit 2026-05-08.
        var build = new BuildHandlers(bridge, _resourcesDir!, gate);
        var cleanup = new CleanupHandlers(bridge, _resourcesDir!, gate);
        bridge.Register(build);
        bridge.Register(cleanup);
        _closeGuard = new CloseGuard(build, cleanup, bridge, AskToCancelBuild, () => Dispatcher.Invoke(Close));
        bridge.Register(new UpdateHandlers(notifier, bridge, gate));

        return (bridge, notifier);
    }
}
