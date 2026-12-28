using System;
using System.IO;
using System.Linq;
using System.Security.AccessControl;
using System.Security.Principal;
using Tiny11Options.Launcher.Extraction;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

/// Needs administrator rights, as the launcher itself does.
public sealed class ProtectedFolderTests : IDisposable
{
    private readonly string _parent = Directory.CreateTempSubdirectory("tiny11-protected-").FullName;
    private readonly string _folder;

    public ProtectedFolderTests() => _folder = Path.Combine(_parent, "tiny11options");

    public void Dispose() => Directory.Delete(_parent, recursive: true);

    private string[] MovedAside() => Directory.GetFileSystemEntries(_parent, "tiny11options.untrusted-*");

    [Fact]
    public void ANewFolder_IsProtected_AndSoIsWhatIsPutInIt()
    {
        ProtectedFolder.Ensure(_folder);
        Assert.True(ProtectedFolder.IsTrusted(_folder));

        var file = Path.Combine(Directory.CreateDirectory(Path.Combine(_folder, "resources", "1.0")).FullName, "a.ps1");
        File.WriteAllText(file, "");
        var privileged = new[] { WellKnownSidType.BuiltinAdministratorsSid, WellKnownSidType.LocalSystemSid }.Select(t => new SecurityIdentifier(t, null)).ToArray();
        foreach (FileSystemAccessRule rule in new FileInfo(file).GetAccessControl().GetAccessRules(true, true, typeof(SecurityIdentifier)))
        {
            if (!privileged.Contains(rule.IdentityReference))
                Assert.Equal((FileSystemRights)0, rule.FileSystemRights & (FileSystemRights.Write | FileSystemRights.Delete | FileSystemRights.ChangePermissions | FileSystemRights.TakeOwnership));
        }
    }

    [Fact]
    public void AProtectedFolder_IsKeptWithItsFiles()
    {
        ProtectedFolder.Ensure(_folder);
        File.WriteAllText(Path.Combine(_folder, "kept.txt"), "");
        ProtectedFolder.Ensure(_folder);
        Assert.True(File.Exists(Path.Combine(_folder, "kept.txt")));
        Assert.Empty(MovedAside());
    }

    [Fact]
    public void AFolderThatIsAlreadyThere_IsNotTrustedForItsName()
    {
        // What any program could have made under %ProgramData%: ordinary, inherited permissions.
        Directory.CreateDirectory(_folder);
        File.WriteAllText(Path.Combine(_folder, "planted.ps1"), "");
        ProtectedFolder.Ensure(_folder);

        Assert.True(ProtectedFolder.IsTrusted(_folder));
        Assert.Empty(Directory.GetFileSystemEntries(_folder));
        Assert.True(File.Exists(Path.Combine(Assert.Single(MovedAside()), "planted.ps1")));
    }

    [Theory]
    [InlineData("owner")]
    [InlineData("writer")]
    [InlineData("inheritance")]
    public void OneWeakPoint_IsEnoughToDistrustAFolder(string weakness)
    {
        ProtectedFolder.Ensure(_folder);
        var folder = new DirectoryInfo(_folder);
        var security = folder.GetAccessControl();
        var users = new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null);
        if (weakness == "owner") security.SetOwner(WindowsIdentity.GetCurrent().User!);
        if (weakness == "writer") security.AddAccessRule(new FileSystemAccessRule(users, FileSystemRights.CreateFiles, AccessControlType.Allow));
        if (weakness == "inheritance") security.SetAccessRuleProtection(isProtected: false, preserveInheritance: true);
        folder.SetAccessControl(security);
        Assert.False(ProtectedFolder.IsTrusted(_folder));
    }

    [Fact]
    public void ALinkToAnotherFolder_IsReplaced_AndItsTargetIsLeftAlone()
    {
        var target = Path.Combine(_parent, "target");
        ProtectedFolder.Ensure(target);
        Directory.CreateSymbolicLink(_folder, target);
        ProtectedFolder.Ensure(_folder);
        Assert.False(new DirectoryInfo(_folder).Attributes.HasFlag(FileAttributes.ReparsePoint));
        Assert.True(Directory.Exists(target));
    }

    [Fact]
    public void OtherVersions_AreDeleted_ExceptWhileOneIsRunning()
    {
        string Version(string name) => Directory.CreateDirectory(Path.Combine(_parent, "resources", name)).FullName;
        var (old, running, current) = (Version("1.0"), Version("1.1"), Version("1.2"));
        File.WriteAllText(Path.Combine(old, "a.ps1"), "");
        File.WriteAllText(Path.Combine(running, "a.ps1"), "");
        using (ProtectedResources.Hold(running))
        {
            ProtectedResources.RemoveOthers(current);
            Assert.False(Directory.Exists(old));
            Assert.True(File.Exists(Path.Combine(running, "a.ps1")));
            Assert.True(Directory.Exists(current));
        }
        ProtectedResources.RemoveOthers(current);
        Assert.False(Directory.Exists(running));
    }
}
