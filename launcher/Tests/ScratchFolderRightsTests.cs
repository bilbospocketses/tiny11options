using System;
using System.IO;
using System.Security.AccessControl;
using System.Security.Principal;
using Tiny11Options.Launcher.Gui.Handlers;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

/// By itself, because these access rights exist only on Windows.
public sealed class ScratchFolderRightsTests : IDisposable
{
    // Also for administrators, and for this folder alone.
    private static readonly FileSystemAccessRule NoNewFiles =
        new(new SecurityIdentifier(WellKnownSidType.WorldSid, null), FileSystemRights.CreateFiles, AccessControlType.Deny);

    private readonly DirectoryInfo _parent = Directory.CreateTempSubdirectory("tiny11-rights-");
    private readonly DirectoryInfo _scratch;

    public ScratchFolderRightsTests() => _scratch = _parent.CreateSubdirectory("scratch");

    public void Dispose() => _parent.Delete(recursive: true);

    private static void WhileNothingCanBeCreatedIn(DirectoryInfo folder, Action check)
    {
        var rights = folder.GetAccessControl();
        rights.AddAccessRule(NoNewFiles);
        folder.SetAccessControl(rights);
        try
        {
            Assert.Throws<UnauthorizedAccessException>(() => File.Create(Path.Combine(folder.FullName, "control")).Dispose());
            check();
        }
        finally
        {
            rights.RemoveAccessRule(NoNewFiles);
            folder.SetAccessControl(rights);
        }
    }

    [Fact]
    public void AnExistingScratchFolder_IsCheckedItself_AndNotTheFolderAboveIt()
    {
        WhileNothingCanBeCreatedIn(_scratch, () => Assert.Equal((false, $"Directory not writable (permission denied): {_scratch.FullName}"),
            PathValidationHandlers.ValidateScratchPath(_scratch.FullName)));
        WhileNothingCanBeCreatedIn(_parent, () => Assert.Equal((true, ""), PathValidationHandlers.ValidateScratchPath(_scratch.FullName)));
    }

    [Fact]
    public void ForAScratchFolderThatIsNotThereYet_TheFolderAboveItIsChecked()
    {
        var missing = Path.Combine(_parent.FullName, "new");
        WhileNothingCanBeCreatedIn(_parent, () => Assert.Equal((false, $"Directory not writable (permission denied): {_parent.FullName}"),
            PathValidationHandlers.ValidateScratchPath(missing)));
        Assert.Equal((true, ""), PathValidationHandlers.ValidateScratchPath(missing));
    }
}
