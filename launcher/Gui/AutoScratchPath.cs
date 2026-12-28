using System;
using System.IO;

namespace Tiny11Options.Launcher.Gui;

// The paths a user starts with, for the page and for headless runs. Nothing is created here: the build does that, or the
// user picks other paths first.
//
// The scratch folder is under %LOCALAPPDATA%, because Documents is often inside OneDrive: it would upload a mounted Windows
// image and hold its files open. Only the finished ISO goes to Documents. Both come from known-folder lookups for the
// user's account, so elevation does not change them, unlike %TEMP%.
internal static class AutoScratchPath
{
    public const string DefaultParentFolderName = "tiny11_outputs";

    /// A scratch folder with a random name of its own: ...\tiny11options-scratch\tiny11-<8 hex digits>.
    public static string Generate()
    {
        var suffix = Convert.ToHexString(System.Security.Cryptography.RandomNumberGenerator.GetBytes(4)).ToLowerInvariant();
        return Path.Combine(DefaultScratchParent(), $"tiny11-{suffix}");
    }

    /// Beside %LOCALAPPDATA%\tiny11options and not in it: Velopack installs the app there, and an uninstall or a new
    /// Setup.exe deletes everything in that folder, also a work folder in which a failed build left an image mounted.
    public static string DefaultScratchParent()
        => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "tiny11options-scratch");

    public static string DefaultOutputFolder()
        => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), DefaultParentFolderName);

    /// Goes with a scratch folder from Generate(). With a scratch folder of the user's choice, the ISO goes beside it.
    public static string DefaultOutputIso(bool coreMode = false)
        => Path.Combine(DefaultOutputFolder(), coreMode ? "tiny11core.iso" : "tiny11.iso");
}
