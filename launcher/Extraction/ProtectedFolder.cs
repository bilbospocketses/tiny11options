using System;
using System.IO;
using System.Security.AccessControl;
using System.Security.Principal;

namespace Tiny11Options.Launcher.Extraction;

/// A folder that only Administrators and SYSTEM can change. The launcher runs scripts from it as administrator, so a
/// program without those rights must not be able to put anything there.
internal static class ProtectedFolder
{
    private static readonly SecurityIdentifier Administrators = new(WellKnownSidType.BuiltinAdministratorsSid, null);
    private static readonly SecurityIdentifier LocalSystem = new(WellKnownSidType.LocalSystemSid, null);
    private static readonly SecurityIdentifier Users = new(WellKnownSidType.BuiltinUsersSid, null);

    private const FileSystemRights Changing =
        FileSystemRights.WriteData | FileSystemRights.AppendData | FileSystemRights.WriteAttributes |
        FileSystemRights.WriteExtendedAttributes | FileSystemRights.Delete | FileSystemRights.DeleteSubdirectoriesAndFiles |
        FileSystemRights.ChangePermissions | FileSystemRights.TakeOwnership |
        (FileSystemRights)0x50000000;  // GENERIC_WRITE and GENERIC_ALL

    /// Any user may create folders under %ProgramData%, so one that is already there is not trusted for its name. If it
    /// is not protected, it is renamed, never deleted, and a new one takes its place.
    public static void Ensure(string path)
    {
        if (Path.Exists(path) && !IsTrusted(path))
            Directory.Move(path, $"{path}.untrusted-{Guid.NewGuid():N}");
        if (!Path.Exists(path)) new DirectoryInfo(path).Create(NewSecurity());
        // Also covers a folder that somebody else created in the moment between.
        if (!IsTrusted(path))
            throw new UnauthorizedAccessException($"{path} can be changed by programs that are not running as administrator, so it is not safe to use. Delete it and start tiny11options again.");
    }

    public static bool IsTrusted(string path)
    {
        var folder = new DirectoryInfo(path);
        if (!folder.Exists || folder.Attributes.HasFlag(FileAttributes.ReparsePoint)) return false;

        var security = folder.GetAccessControl(AccessControlSections.Owner | AccessControlSections.Access);
        // The owner can always change the permissions. Inherited ones come from %ProgramData%, where users may write.
        if (!security.AreAccessRulesProtected || !IsPrivileged(security.GetOwner(typeof(SecurityIdentifier)))) return false;
        foreach (FileSystemAccessRule rule in security.GetAccessRules(true, true, typeof(SecurityIdentifier)))
        {
            if (rule.AccessControlType == AccessControlType.Allow
                && !IsPrivileged(rule.IdentityReference)
                && (rule.FileSystemRights & Changing) != 0)
                return false;
        }
        return true;
    }

    private static bool IsPrivileged(IdentityReference? who) => Administrators.Equals(who) || LocalSystem.Equals(who);

    private static DirectorySecurity NewSecurity()
    {
        const InheritanceFlags all = InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit;
        var security = new DirectorySecurity();
        security.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        security.SetOwner(Administrators);
        security.AddAccessRule(new FileSystemAccessRule(Administrators, FileSystemRights.FullControl, all, PropagationFlags.None, AccessControlType.Allow));
        security.AddAccessRule(new FileSystemAccessRule(LocalSystem, FileSystemRights.FullControl, all, PropagationFlags.None, AccessControlType.Allow));
        security.AddAccessRule(new FileSystemAccessRule(Users, FileSystemRights.ReadAndExecute, all, PropagationFlags.None, AccessControlType.Allow));
        return security;
    }
}
