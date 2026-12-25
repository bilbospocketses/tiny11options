using System;

namespace Tiny11Options.Launcher.Gui;

/// What the WebView is allowed to show. The page can start elevated scripts through the bridge, so nothing but the app's
/// own page may be loaded or listened to.
internal static class AppPage
{
    public const string Host = "app.local";

    public static bool IsAppUrl(string? url)
        => Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Scheme == Uri.UriSchemeHttp && uri.Host == Host && uri.IsDefaultPort;

    /// The browser's right-click menu also has Back, Reload and the like, which would throw away the state of a running
    /// build. Only the commands for text stay. The names are WebView2's own, in every display language.
    public static bool KeepsMenuItem(string name)
        => name is "cut" or "copy" or "paste" or "undo" or "redo" or "selectAll";
}
