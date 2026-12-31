using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Security.AccessControl;
using System.Security.Principal;
using Xunit;

namespace Tiny11Options.Launcher.Tests.Ui;

/// Folders with a short link in them, as a build that was killed leaves them under ProgramData. What a test puts there
/// goes when the test ends, also when it fails.
internal sealed class LeftLinks : IDisposable
{
    /// The owner and the rights that a build gives such a folder.
    public const string Ours = "O:BAD:P(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)";

    /// Let a system without Windows permissions and junctions put its own in their place. "O:ME" is the user of the test.
    public static Action<string, string> CreateFolder { get; set; } = (path, sddl) =>
    {
        var rights = new DirectorySecurity();
        rights.SetSecurityDescriptorSddlForm(sddl.Replace("O:ME", "O:" + WindowsIdentity.GetCurrent().User));
        new DirectoryInfo(path).Create(rights);
    };

    public static Action<string, string> CreateJunction { get; set; } = (link, target) =>
    {
        var psi = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "cmd.exe"), $"/d /c mklink /J \"{link}\" \"{target}\"")
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true,
        };
        using var mklink = Process.Start(psi)!;
        mklink.StandardOutput.ReadToEnd();
        mklink.WaitForExit();
        Assert.Equal(0, mklink.ExitCode);
    };

    private readonly List<string> _folders = new();

    public static string NewName() => "t11-" + Guid.NewGuid().ToString("N")[..8];

    /// A folder under ProgramData with a link "l" to the target, which is created if it is not there.
    public string Add(string target, string sddl = Ours, string? name = null)
    {
        var folder = Reserve(name ?? NewName());
        Fill(folder, target, sddl);
        return folder;
    }

    /// Only a link under ProgramData, to such a folder at another place.
    public string AddLinkTo(string folder, string target)
    {
        var link = Reserve(NewName());
        Fill(folder, target, Ours);
        CreateJunction(link, folder);
        return link;
    }

    private string Reserve(string name)
    {
        var folder = Path.Combine(RecoveryCommands.ProgramData, name);
        Assert.False(Path.Exists(folder), folder + " is in the way");
        _folders.Add(folder);
        return folder;
    }

    private static void Fill(string folder, string target, string sddl)
    {
        CreateFolder(folder, sddl);
        Directory.CreateDirectory(target);
        CreateJunction(Path.Combine(folder, "l"), target);
        Assert.Equal(target, new DirectoryInfo(Path.Combine(folder, "l")).LinkTarget, ignoreCase: true);
    }

    public void Dispose()
    {
        foreach (var folder in _folders.Where(Directory.Exists))
        {
            foreach (var item in new DirectoryInfo(folder).GetFileSystemInfos()) item.Delete();
            Directory.Delete(folder);
        }
    }
}
