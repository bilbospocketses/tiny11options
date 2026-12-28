using System;
using System.IO;
using System.Linq;
using Tiny11Options.Launcher.Gui.Handlers;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class PathValidationHandlersTests
{
    // -----------------------------------------------------------------------
    // ValidateScratchPath
    // -----------------------------------------------------------------------

    [Fact]
    public void ValidateScratchPath_EmptyString_IsInvalid()
    {
        var (valid, message) = PathValidationHandlers.ValidateScratchPath("");
        Assert.False(valid);
        Assert.Contains("required", message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void ValidateScratchPath_WhitespaceOnly_IsInvalid()
    {
        var (valid, message) = PathValidationHandlers.ValidateScratchPath("   ");
        Assert.False(valid);
        Assert.Contains("required", message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void ValidateScratchPath_GarbageInput_IsInvalidWithFormatMessage()
    {
        var (valid, message) = PathValidationHandlers.ValidateScratchPath("asdf jkl");
        Assert.False(valid);
        Assert.Contains("valid Windows path format", message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void ValidateScratchPath_ValidPathUnderExistingParent_IsValid()
    {
        // Use %TEMP% as a known-existing parent. The sub-directory itself need
        // not exist (scratch is created at build time, not at validation time).
        var subdir = Path.Combine(Path.GetTempPath(), "tiny11-test-" + Guid.NewGuid().ToString("N")[..8]);
        var (valid, message) = PathValidationHandlers.ValidateScratchPath(subdir);
        Assert.True(valid, $"Expected valid; got message: '{message}'");
        Assert.Equal("", message);
    }

    [Fact]
    public void ValidateScratchPath_ParentDoesNotExist_IsInvalid()
    {
        var path = @"C:\definitely-not-a-real-dir-12345\sub";
        var (valid, message) = PathValidationHandlers.ValidateScratchPath(path);
        Assert.False(valid);
        Assert.Contains("Parent directory does not exist", message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void ValidateScratchPath_TheRootOfADriveThatIsNotThere_IsInvalid()
    {
        var used = DriveInfo.GetDrives().Select(drive => char.ToUpperInvariant(drive.Name[0])).ToHashSet();
        var root = Enumerable.Range('D', 23).Select(letter => (char)letter).Last(letter => !used.Contains(letter)) + @":\";
        Assert.Equal((false, $"The drive does not exist: {root}"), PathValidationHandlers.ValidateScratchPath(root));
    }

    [Fact]
    public void ValidateScratchPath_PathIsExistingFile_IsInvalid()
    {
        // Create a real temp file; the path points at a file, not a directory.
        var tmpFile = Path.GetTempFileName();
        try
        {
            var (valid, message) = PathValidationHandlers.ValidateScratchPath(tmpFile);
            Assert.False(valid);
            Assert.Contains("file, not a directory", message, StringComparison.OrdinalIgnoreCase);
        }
        finally
        {
            File.Delete(tmpFile);
        }
    }

    [Fact]
    public void ValidateScratchPath_UncStylePath_PassesFormatCheck()
    {
        // UNC paths look like \\server\share\subdir.
        // \\server doesn't actually exist on this box, so the parent-exists
        // check will fail -- but the format check must NOT be what rejects it.
        var (_, message) = PathValidationHandlers.ValidateScratchPath(@"\\server\share\subdir");
        Assert.DoesNotContain("valid Windows path format", message, StringComparison.OrdinalIgnoreCase);
    }

    // -----------------------------------------------------------------------
    // ValidateOutputPath
    // -----------------------------------------------------------------------

    [Fact]
    public void ValidateOutputPath_EmptyString_IsInvalid()
    {
        var (valid, message) = PathValidationHandlers.ValidateOutputPath("");
        Assert.False(valid);
        Assert.Contains("required", message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void ValidateOutputPath_GarbageInput_IsInvalidWithFormatMessage()
    {
        var (valid, message) = PathValidationHandlers.ValidateOutputPath("not a path at all");
        Assert.False(valid);
        Assert.Contains("valid Windows path format", message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void ValidateOutputPath_ValidPathUnderExistingParent_IsValid()
    {
        var file = Path.Combine(Path.GetTempPath(), "tiny11-test-output-" + Guid.NewGuid().ToString("N")[..8] + ".iso");
        var (valid, message) = PathValidationHandlers.ValidateOutputPath(file);
        Assert.True(valid, $"Expected valid; got message: '{message}'");
        Assert.Equal("", message);
    }

    [Fact]
    public void ValidateOutputPath_PathIsExistingDirectory_IsInvalid()
    {
        // %TEMP% itself is a directory — output must be a file location.
        var dir = Path.GetTempPath().TrimEnd('\\', '/');
        var (valid, message) = PathValidationHandlers.ValidateOutputPath(dir);
        Assert.False(valid);
        Assert.Contains("existing directory", message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void ValidateOutputPath_ParentDirectoryDoesNotExist_IsInvalid()
    {
        var path = @"C:\definitely-not-a-real-dir-12345\output.iso";
        var (valid, message) = PathValidationHandlers.ValidateOutputPath(path);
        Assert.False(valid);
        Assert.Contains("Output directory does not exist", message, StringComparison.OrdinalIgnoreCase);
    }

    // -----------------------------------------------------------------------
    // Writability probe smoke tests
    //
    // These verify the probe runs end-to-end on a writable directory without
    // surfacing a false-negative permission error. Negative-permission cases
    // (e.g. read-only volumes) are not exercised because reliably setting one
    // up cross-machine without admin is not worth the test-fixture cost --
    // the production error paths are simple `catch` blocks with no branches.
    // -----------------------------------------------------------------------

    [Fact]
    public void ValidateScratchPath_OnWritableTempParent_PassesProbeAndCleansUp()
    {
        var tempDir = Path.GetTempPath().TrimEnd('\\', '/');
        var subdir = Path.Combine(tempDir, "tiny11-test-scratch-probe-" + Guid.NewGuid().ToString("N")[..8]);

        var (valid, message) = PathValidationHandlers.ValidateScratchPath(subdir);

        Assert.True(valid, $"Expected valid (probe should succeed on writable temp); got message: '{message}'");
        Assert.Equal("", message);
        // Probe file should be cleaned up by TryDeleteProbe -- nothing matching
        // the .tiny11-write-probe-* pattern should linger in temp from this call.
        var leftovers = Directory.GetFiles(tempDir, ".tiny11-write-probe-*.tmp");
        Assert.Empty(leftovers);
    }

    [Fact]
    public void ValidateOutputPath_OnWritableTempParent_PassesProbeAndCleansUp()
    {
        var tempDir = Path.GetTempPath().TrimEnd('\\', '/');
        var file = Path.Combine(tempDir, "tiny11-test-output-probe-" + Guid.NewGuid().ToString("N")[..8] + ".iso");

        var (valid, message) = PathValidationHandlers.ValidateOutputPath(file);

        Assert.True(valid, $"Expected valid (probe should succeed on writable temp); got message: '{message}'");
        Assert.Equal("", message);
        var leftovers = Directory.GetFiles(tempDir, ".tiny11-write-probe-*.tmp");
        Assert.Empty(leftovers);
    }

    // -----------------------------------------------------------------------
    // The default tiny11_outputs folder, which does not exist before the first build
    // -----------------------------------------------------------------------

    private static string MissingOutputsFolder()
        => Path.Combine(Path.GetTempPath(), "tiny11-test-outputs-" + Guid.NewGuid().ToString("N"));

    [Fact]
    public void APathInTheMissingDefaultFolder_IsValid()
    {
        var outputs = MissingOutputsFolder();
        Assert.Equal((true, ""), PathValidationHandlers.ValidateOutputPath(Path.Combine(outputs, "win11-lite.iso"), outputs));
        Assert.Equal((true, ""), PathValidationHandlers.ValidateScratchPath(Path.Combine(outputs, "my-scratch"), outputs));
        Assert.False(Directory.Exists(outputs), "Validation must not create the folder.");
    }

    [Fact]
    public void APathInAnyOtherMissingFolder_IsStillInvalid()
    {
        var outputs = MissingOutputsFolder();
        Assert.False(PathValidationHandlers.ValidateOutputPath(Path.Combine(outputs, "sub", "x.iso"), outputs).Valid);
        Assert.False(PathValidationHandlers.ValidateScratchPath(Path.Combine(outputs, "sub", "x"), outputs).Valid);
        Assert.False(PathValidationHandlers.ValidateOutputPath(Path.Combine(outputs, "x.iso")).Valid);
    }

    [Fact]
    public void CreateDefaultOutputFolder_CreatesOnlyThatFolder()
    {
        var outputs = MissingOutputsFolder();
        try
        {
            PathValidationHandlers.CreateDefaultOutputFolder(Path.Combine(outputs, "sub", "x.iso"), outputs);
            Assert.False(Directory.Exists(outputs));
            PathValidationHandlers.CreateDefaultOutputFolder(Path.Combine(outputs, "x.iso"), outputs);
            Assert.True(Directory.Exists(outputs));
        }
        finally { if (Directory.Exists(outputs)) Directory.Delete(outputs); }
    }

    // -----------------------------------------------------------------------
    // Folders the build would delete
    // -----------------------------------------------------------------------

    private static string NewScratch() => Directory.CreateTempSubdirectory("tiny11-test-scratch-").FullName;

    [Theory]
    [InlineData("tiny11")]
    [InlineData("scratchdir")]
    [InlineData("source")]
    [InlineData("mount")]
    public void ValidateScratchPath_RefusesAWorkFolderThatIsNotOurs(string name)
    {
        var scratch = NewScratch();
        try
        {
            var folder = Path.Combine(scratch, name);
            Directory.CreateDirectory(folder);
            Assert.Equal((true, ""), PathValidationHandlers.ValidateScratchPath(scratch));

            File.WriteAllText(Path.Combine(folder, "mine.txt"), "");
            var (valid, message) = PathValidationHandlers.ValidateScratchPath(scratch);
            Assert.False(valid);
            Assert.Contains(folder, message);

            File.WriteAllText(folder + ".tiny11", "");
            Assert.Equal((true, ""), PathValidationHandlers.ValidateScratchPath(scratch));
        }
        finally { Directory.Delete(scratch, recursive: true); }
    }

    [Fact]
    public void ValidateScratchPath_RefusesAFileWithTheNameOfAWorkFolder()
    {
        var scratch = NewScratch();
        try
        {
            File.WriteAllText(Path.Combine(scratch, "source"), "");
            Assert.False(PathValidationHandlers.ValidateScratchPath(scratch).Valid);
        }
        finally { Directory.Delete(scratch, recursive: true); }
    }

    [Fact]
    public void OutputConflict_NamesTheSourceIsoAndTheWorkFolders()
    {
        var root = Path.GetTempPath();
        var scratch = Path.Combine(root, "s");
        var source = Path.Combine(root, "win.iso");
        string? Conflict(string output) => PathValidationHandlers.OutputConflict(output, source, scratch);

        // Word for word what the build scripts say, see Assert-Tiny11OutputIsNotSource, with both paths in full.
        Assert.Equal($"The output ISO '{Path.Combine(root, "WIN.iso")}' is the source ISO '{source}', which the build would overwrite. Choose another name for the output ISO.",
            PathValidationHandlers.OutputConflict(Path.Combine(root, "x", "..", "WIN.iso"), Path.Combine(root, "y", "..", "win.iso"), scratch));
        foreach (var name in new[] { "tiny11", "scratchdir", "source", "mount" })
        {
            Assert.Contains(Path.Combine(scratch, name), Conflict(Path.Combine(scratch, name, "deep", "out.iso")));
            // The folder itself, which does not have to exist yet.
            foreach (var path in new[] { Path.Combine(scratch, name), Path.Combine(scratch, name.ToUpperInvariant()) + Path.DirectorySeparatorChar })
                Assert.Equal($"The output path is {Path.Combine(scratch, name)}, a folder that the build deletes. Choose another folder and add a file name, such as tiny11.iso.", Conflict(path));
        }
        Assert.Null(Conflict(Path.Combine(scratch, "tiny11.iso")));
        Assert.Null(Conflict(Path.Combine(scratch, "tiny11-isos", "out.iso")));
        Assert.Null(PathValidationHandlers.OutputConflict(Path.Combine(root, "out.iso"), "D", ""));
    }

    [Theory]
    [InlineData("tiny11")]
    [InlineData("scratchdir")]
    [InlineData("source")]
    [InlineData("mount")]
    public void OutputConflict_RefusesASourceInsideAWorkFolder(string name)
    {
        // The build would refuse it too, but the page then offers the cleanup, which deletes that folder with the ISO.
        var scratch = Path.Combine(Path.GetTempPath(), "s");
        string? Conflict(string source) => PathValidationHandlers.OutputConflict(Path.Combine(Path.GetTempPath(), "out.iso"), source, scratch);

        var iso = Path.Combine(scratch, name.ToUpperInvariant(), "deep", "win.ISO");
        // Word for word what the build scripts say, see Assert-Tiny11IsoOutsideWorkDir.
        var refusal = $"The source ISO '{iso}' is inside '{Path.Combine(scratch, name)}', a folder the build deletes. Move the ISO to another folder, or choose another scratch folder.";
        Assert.Equal(refusal, Conflict(iso));
        Assert.Equal(refusal, Conflict(Path.Combine(scratch, "x", "..", name.ToUpperInvariant(), "deep", "win.ISO")));

        Assert.Null(Conflict(Path.Combine(scratch, "win.iso")));
        Assert.Null(Conflict(Path.Combine(scratch, name + "-isos", "win.iso")));
        foreach (var drive in new[] { "E", "E:", @"E:\" }) Assert.Null(Conflict(drive));
    }

    [Fact]
    public void ATrailingSeparator_IsFineForAFolder_AndNotForAFile()
    {
        var scratch = NewScratch();
        try
        {
            var folder = Path.Combine(scratch, "new") + Path.DirectorySeparatorChar;
            Assert.Equal((true, ""), PathValidationHandlers.ValidateScratchPath(folder));
            Assert.Contains("not a file", PathValidationHandlers.ValidateOutputPath(folder).Message);
        }
        finally { Directory.Delete(scratch, recursive: true); }
    }

    [Fact]
    public async System.Threading.Tasks.Task ValidateOutput_SaysWhetherTheIsoExists()
    {
        var file = Path.GetTempFileName();
        async System.Threading.Tasks.Task<bool> ExistsAsync()
        {
            var reply = await new PathValidationHandlers().HandleAsync("validate-output", new System.Text.Json.Nodes.JsonObject { ["path"] = file });
            Assert.True(reply!.Payload!["valid"]!.GetValue<bool>());
            return reply.Payload["exists"]!.GetValue<bool>();
        }
        Assert.True(await ExistsAsync());
        File.Delete(file);
        Assert.False(await ExistsAsync());
    }

    [Fact]
    public void BothDefaultFolders_AreAcceptedWhileMissing()
    {
        // Whether they are missing depends on the PC. Either way a path in them must pass.
        Assert.Equal((true, ""), PathValidationHandlers.ValidateScratchPath(Path.Combine(Gui.AutoScratchPath.DefaultScratchParent(), "tiny11-" + Guid.NewGuid().ToString("N"))));
        Assert.Equal((true, ""), PathValidationHandlers.ValidateOutputPath(Path.Combine(Gui.AutoScratchPath.DefaultOutputFolder(), Guid.NewGuid().ToString("N") + ".iso")));
    }
}
