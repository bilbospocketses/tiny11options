using System;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Threading;
using Tiny11Options.Launcher.Subprocess;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

/// By itself, because access rights on a mutex exist only on Windows.
public class BuildLockAccessTests
{
    [Fact]
    public void ALockThatWeMayNotOpen_IsThere()
    {
        var name = $@"Global\tiny11options-test-{Guid.NewGuid():N}";
        var nobody = new MutexSecurity();
        nobody.AddAccessRule(new MutexAccessRule(new SecurityIdentifier(WellKnownSidType.WorldSid, null), MutexRights.FullControl, AccessControlType.Deny));
        using var mutex = MutexAcl.Create(false, name, out _, nobody);

        Assert.Throws<UnauthorizedAccessException>(() => Mutex.TryOpenExisting(name, out _));  // the control
        Assert.True(BuildLock.Exists(name));
    }
}
