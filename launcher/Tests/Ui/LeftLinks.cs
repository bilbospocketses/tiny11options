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
        var (folder, wanted) = (new DirectoryInfo(path), RightsFrom(sddl));
        folder.Create(wanted);
        if (wanted.AreAccessRulesProtected) return;
        // Inheritance is turned on afterwards, so that the rights of the folder above really come in.
        var rights = folder.GetAccessControl();
        rights.SetAccessRuleProtection(isProtected: false, preserveInheritance: true);
        folder.SetAccessControl(rights);
    };

    /// Reads the folder back from the disk and fails when it does not have the owner and the rights that a test asked for.
    public static Action<string, string> CheckFolder { get; set; } = (path, sddl) =>
    {
        var (asked, onDisk) = (RightsFrom(sddl), new DirectoryInfo(path).GetAccessControl());
        var wanted = Describe(asked, inherits: !asked.AreAccessRulesProtected);
        var found = Describe(onDisk, inherits: onDisk.GetAccessRules(false, true, typeof(SecurityIdentifier)).Count > 0);
        Assert.True(wanted == found, $"{path} is not the folder that the test asked for.\nWanted: {wanted}\nFound:  {found}");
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

    private static DirectorySecurity RightsFrom(string sddl)
    {
        var rights = new DirectorySecurity();
        rights.SetSecurityDescriptorSddlForm(sddl.Replace("O:ME", "O:" + WindowsIdentity.GetCurrent().User));
        return rights;
    }

    // In words, because Windows can write the same rights as different SDDL.
    private static string Describe(DirectorySecurity rights, bool inherits)
    {
        var own = rights.GetAccessRules(true, false, typeof(SecurityIdentifier)).Cast<FileSystemAccessRule>()
            .Select(r => $"{r.AccessControlType} {r.IdentityReference.Value} 0x{(int)r.FileSystemRights:x} [{r.InheritanceFlags}; {r.PropagationFlags}]");
        return $"owner {rights.GetOwner(typeof(SecurityIdentifier))?.Value}; inheritance {(rights.AreAccessRulesProtected ? "off" : "on")}; "
            + $"inherited entries: {(inherits ? "yes" : "no")}; own entries: {string.Join(", ", own.Order(StringComparer.Ordinal))}";
    }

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
        CheckFolder(folder, sddl);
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
