Set-StrictMode -Version Latest

function Resolve-FullPath {
    param([Parameter(Mandatory)][string]$Path)
    # A relative path starts at PowerShell's own location, which is not the current folder of the
    # process. A full path stays as it is.
    if ($Path -match '^([a-zA-Z]:[\\/]|[\\/]{2})') { return $Path }
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)     # takes [ ] literally
}

function Resolve-Tiny11Source {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$InputPath)
    if ($InputPath -match '^[a-zA-Z]$') {
        return [pscustomobject]@{ Kind='DriveLetter'; DriveLetter=$InputPath.ToUpper(); IsoPath=$null }
    }
    if ($InputPath -match '^[a-zA-Z]:\\?$') {
        return [pscustomobject]@{ Kind='DriveLetter'; DriveLetter=$InputPath.Substring(0,1).ToUpper(); IsoPath=$null }
    }
    if ($InputPath -like '*.iso') {
        # Windows mounts an ISO only by its full path.
        return [pscustomobject]@{ Kind='IsoFile'; DriveLetter=$null; IsoPath=(Resolve-FullPath -Path $InputPath) }
    }
    throw "Unrecognized source: '$InputPath'. Expected an .iso file path or a drive letter (E, E:, E:\)."
}

# ---------- The output ISO must not be the source ISO ----------
# Two paths can lead to one file: by a link, a short 8.3 name, a subst or a network drive. What tells
# is the volume and the number of the file on it, which Windows gives for an open file. It is opened
# with the right to read its attributes and no more, so it does not matter who else has it open.
$script:FileIdentityCode = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace Tiny11
{
    public sealed class FileIdentity
    {
        public uint Serial;
        public ulong Index;
        public ulong Size;
        public long Written;
        public string FinalPath;
        public bool IsLocal;

        [StructLayout(LayoutKind.Sequential, Pack = 4)]
        public struct Information
        {
            public uint Attributes;
            public long Created;
            public long Accessed;
            public long Written;
            public uint Serial;
            public uint SizeHigh;
            public uint SizeLow;
            public uint Links;
            public uint IndexHigh;
            public uint IndexLow;
        }

        [DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        private static extern SafeFileHandle CreateFile(string path, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetFileInformationByHandle(SafeFileHandle file, out Information information);

        [DllImport("kernel32.dll", EntryPoint = "GetFinalPathNameByHandleW", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        private static extern uint GetFinalPathNameByHandle(SafeFileHandle file, StringBuilder path, uint length, uint flags);

        [DllImport("kernel32.dll", EntryPoint = "GetDiskFreeSpaceExW", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetDiskFreeSpaceEx(string folder, out ulong available, out ulong total, out ulong free);

        [DllImport("kernel32.dll", EntryPoint = "MoveFileExW", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool MoveFileEx(string from, string to, uint flags);

        // What this user may still write there. Unlike DriveInfo, also for a share and a drive mounted in a folder.
        public static ulong FreeBytes(string folder)
        {
            ulong available, total, free;
            if (!GetDiskFreeSpaceEx(folder.TrimEnd('\\') + "\\", out available, out total, out free)) throw new Win32Exception(Marshal.GetLastWin32Error());
            return available;
        }

        // Puts a file in the place of another one, or leaves both as they are.
        public static void MoveOver(string from, string to)
        {
            if (!MoveFileEx(from, to, 1)) throw new Win32Exception(Marshal.GetLastWin32Error());     // MOVEFILE_REPLACE_EXISTING
        }

        // Null when there is no such file. Throws when Windows does not say.
        public static FileIdentity Read(string path)
        {
            if (path.Length >= 260 && !path.StartsWith(@"\\?\", StringComparison.Ordinal))
                path = path.StartsWith(@"\\", StringComparison.Ordinal) ? @"\\?\UNC\" + path.Substring(2) : @"\\?\" + path;
            // FILE_READ_ATTRIBUTES; shared for everything; OPEN_EXISTING; FILE_FLAG_BACKUP_SEMANTICS, for a folder.
            using (SafeFileHandle file = CreateFile(path, 0x80, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero))
            {
                if (file.IsInvalid)
                {
                    int error = Marshal.GetLastWin32Error();
                    if (error == 2 || error == 3) return null;     // no such file, no such folder or drive
                    throw new Win32Exception(error);
                }
                Information found;
                if (!GetFileInformationByHandle(file, out found)) throw new Win32Exception(Marshal.GetLastWin32Error());
                FileIdentity identity = new FileIdentity();
                identity.Serial = found.Serial;
                identity.Index = ((ulong)found.IndexHigh << 32) | found.IndexLow;
                identity.Size = ((ulong)found.SizeHigh << 32) | found.SizeLow;
                identity.Written = found.Written;
                StringBuilder final = new StringBuilder(32768);
                uint length = GetFinalPathNameByHandle(file, final, (uint)final.Capacity, 0);
                if (length > 0 && length < final.Capacity) identity.FinalPath = final.ToString();
                identity.IsLocal = identity.FinalPath != null && !identity.FinalPath.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase);
                return identity;
            }
        }
    }
}
'@

function Initialize-FileIdentity {
    if (-not ('Tiny11.FileIdentity' -as [type])) { Add-Type -TypeDefinition $script:FileIdentityCode -ErrorAction Stop }
}

function Get-FileIdentity {
    param([Parameter(Mandatory)][string]$Path)
    Initialize-FileIdentity
    [Tiny11.FileIdentity]::Read($Path)
}

function Get-FreeSpace {
    param([Parameter(Mandatory)][string]$Folder)
    Initialize-FileIdentity
    [Tiny11.FileIdentity]::FreeBytes($Folder)
}

function Move-Tiny11FileOver {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Destination)
    # In one step, so that there is a whole file with that name at every moment. Move-Item -Force
    # deletes the old file first, and when the move then fails, that one is lost.
    Initialize-FileIdentity
    [Tiny11.FileIdentity]::MoveOver($Path, $Destination)
}

function Test-NoFile {
    param([Parameter(Mandatory)][string]$Path)
    # Is there surely nothing with this name? False also when Windows does not say.
    try { $null = [System.IO.File]::GetAttributes($Path); $false }
    catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] { $true }
    catch { $false }
}

function Get-DiskImageOfDrive {
    param([Parameter(Mandatory)][string]$DriveLetter)
    Get-Volume -DriveLetter $DriveLetter -ErrorAction Stop | Get-DiskImage -ErrorAction Stop
}

function Get-AttachedIsoPath {
    param([Parameter(Mandatory)][string]$DriveLetter)
    # The ISO file behind a drive letter, or nothing: a real DVD, a USB stick, a subst or network
    # drive, or no answer.
    try { Get-DiskImageOfDrive -DriveLetter $DriveLetter | ForEach-Object { $_.ImagePath } | Where-Object { $_ } | Select-Object -First 1 }
    catch { Write-Verbose "No ISO file is known for drive ${DriveLetter}: $_" }
}

function Test-SameFile {
    param([Parameter(Mandatory)][string]$One, [Parameter(Mandatory)][string]$Other)
    # Both are full paths. Throws when it cannot be told: the caller must not read that as "no".
    if ($One -ieq $Other) { return $true }
    # A file that does not exist is not another name of one that does. Most builds end here.
    if (Test-NoFile -Path $Other) { return $false }

    $a = Get-FileIdentity -Path $One
    $b = Get-FileIdentity -Path $Other
    if (-not $a -or -not $b) { return $false }     # no such source, or a link that leads nowhere
    if ($a.Serial -and $a.Index -and $b.Serial -and $b.Index) {
        if ($a.Serial -eq $b.Serial) { return ($a.Index -eq $b.Index) }
        if ($a.IsLocal -and $b.IsLocal) { return $false }
    }
    # A server can give one file other numbers through another share, or none at all.
    if ($a.FinalPath -and $a.FinalPath -ieq $b.FinalPath) { return $true }
    if ($a.Size -ne $b.Size -or $a.Written -ne $b.Written) { return $false }
    throw 'they have the same size and date, and Windows does not say more about files on this drive.'
}

function Assert-Tiny11OutputIsNotSource {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$OutputPath)
    # The build would write over the user's own ISO. Nothing else stops it: a Core build detaches the
    # source right after the copy, and from then on the file is free. Every script calls this before
    # it mounts anything, and both pipelines do through New-Tiny11OutputFolder.
    $resolved = Resolve-Tiny11Source -InputPath $Source
    $output = [System.IO.Path]::GetFullPath((Resolve-FullPath -Path $OutputPath))
    # First, whether it is the name of a file at all: oscdimg would refuse a folder, at the very end.
    if ($OutputPath -match '[\\/]\s*$' -or [System.IO.Directory]::Exists($output)) { throw "The output path '$OutputPath' is a folder. Please add a file name, such as tiny11.iso." }
    $iso = $resolved.IsoPath
    if ($resolved.Kind -eq 'DriveLetter') {
        if (Test-NoFile -Path $output) { return }
        $iso = Get-AttachedIsoPath -DriveLetter $resolved.DriveLetter
        # Without an answer the build goes on: no build detaches a drive it was given, so an ISO there stays attached, and in use, to the end.
        if (-not $iso) { return }
    }
    $iso = [System.IO.Path]::GetFullPath($iso)
    try { $same = Test-SameFile -One $iso -Other $output }
    catch { throw "Whether the output ISO '$output' is the source ISO '$iso' could not be found out: $($_.Exception.GetBaseException().Message.TrimEnd('.')). Choose the name of a file that does not exist yet for the output ISO." }
    if ($same) { throw "The output ISO '$output' is the source ISO '$iso', which the build would overwrite. Choose another name for the output ISO." }
}

function Find-FolderAbove {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)] $Folder)
    # Is $Folder, by its identity, $Path itself or a folder above it? Also gives the identity of the
    # nearest one that is there, and why Windows did not say enough about one of them.
    $separator = [System.IO.Path]::DirectorySeparatorChar
    $nearest = $unknown = $null
    for ($p = $Path; $p; $p = [System.IO.Path]::GetDirectoryName($p)) {
        try { $at = Get-FileIdentity -Path $p }
        catch { $unknown = $_; continue }     # a folder further up can still give the answer
        if (-not $at) { continue }            # not there yet
        if (-not $nearest) { $nearest = $at }
        $found = $at.FinalPath -and $Folder.FinalPath -and "$($at.FinalPath)$separator".StartsWith($Folder.FinalPath.TrimEnd('\', '/') + $separator, [StringComparison]::OrdinalIgnoreCase)
        # A network drive that leads back to this PC has another path in the end, but the same volume and number.
        if ($at.Serial -and $at.Index -and $Folder.Serial -and $Folder.Index) {
            if ($at.Serial -eq $Folder.Serial -and $at.Index -eq $Folder.Index) { $found = $true }
        } elseif (-not ($at.FinalPath -and $at.IsLocal -and $Folder.FinalPath -and $Folder.IsLocal)) { $unknown = 'the drive does not tell its folders apart' }
        if ($found) { return @{ Found = $true; Nearest = $nearest; Unknown = $null } }
    }
    @{ Found = $false; Nearest = $nearest; Unknown = $unknown }
}

function Test-InsideFolder {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Folder)
    # Is $Path in $Folder, by its name or by what Windows says about $Path and every folder above it?
    # Throws when Windows does not say enough: the caller must not read that as "no".
    $separator = [System.IO.Path]::DirectorySeparatorChar
    if ($Path.StartsWith($Folder.TrimEnd('\', '/') + $separator, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if (Test-NoFile -Path $Folder) { return $false }
    $real = Get-FileIdentity -Path $Folder
    if (-not $real) { return $false }
    $walk = Find-FolderAbove -Path $Path -Folder $real
    $unknown = $walk.Unknown
    # The names end at the drive letter, and a network drive can start below $Folder. So the folders
    # above it in its share are asked about too, but only when it is on the volume of $Folder: a real
    # server has another one, and what it does not say about its folders is no reason for a warning.
    $near = $walk.Nearest
    if (-not $walk.Found -and $near -and $near.FinalPath -and -not $near.IsLocal -and $near.Serial -and $near.Serial -eq $real.Serial) {
        $walk = Find-FolderAbove -Path ($near.FinalPath -replace '^\\\\\?\\UNC\\', '\\') -Folder $real
        if (-not $unknown) { $unknown = $walk.Unknown }
    }
    if ($walk.Found) { return $true }
    if ($unknown) { throw $unknown }
    $false
}

function Assert-Tiny11IsoOutsideWorkDir {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$OutputPath, [Parameter(Mandatory)][string[]]$WorkDir)
    # Both pipelines call this before Initialize-Tiny11WorkDir, which deletes what an earlier build
    # left in the work folders: the user's ISO in one of them would go too. A new ISO in there would
    # be deleted after "Build complete".
    $sourceIso = (Resolve-Tiny11Source -InputPath $Source).IsoPath     # nothing for a drive letter
    $isos = [ordered]@{}
    if ($sourceIso) { $isos.source = [System.IO.Path]::GetFullPath($sourceIso) }
    $isos.output = [System.IO.Path]::GetFullPath((Resolve-FullPath -Path $OutputPath))
    foreach ($d in $WorkDir) {
        $folder = [System.IO.Path]::GetFullPath($d)
        foreach ($which in $isos.Keys) {
            $iso = $isos[$which]
            if ($iso.TrimEnd('\', '/') -ieq $folder.TrimEnd('\', '/')) { throw "The $which path '$iso' is itself a folder the build deletes. Choose another folder, and add a file name, such as tiny11.iso." }
            try { $inside = Test-InsideFolder -Path $iso -Folder $folder }
            catch {
                # The names say no, so this is not an error: a server that does not answer would stop every build.
                Write-Warning "Windows does not say whether '$iso' is inside '$folder' ($($_.Exception.GetBaseException().Message)). The build deletes '$folder': if the ISO is in there, it is deleted too."
                continue
            }
            if (-not $inside) { continue }
            if ($which -eq 'source') { throw "The source ISO '$iso' is inside '$folder', a folder the build deletes. Move the ISO to another folder, or choose another scratch folder." }
            $there = if (-not (Test-NoFile -Path $iso)) { ' The file that is there now was left alone. Move it if you want to keep it: the next build with this scratch folder deletes it.' }
            throw "The output ISO '$iso' is inside '$folder', a folder the build deletes. Choose another output path, or another scratch folder.$there"
        }
    }
}

function Get-SourceSize {
    param([Parameter(Mandatory)][string]$Source)
    # The size of the ISO file, or what is on the drive.
    $resolved = Resolve-Tiny11Source -InputPath $Source
    if ($resolved.IsoPath) { return ([System.IO.FileInfo]$resolved.IsoPath).Length }
    $drive = [System.IO.DriveInfo]$resolved.DriveLetter
    $drive.TotalSize - $drive.TotalFreeSpace
}

function Test-SameVolume {
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$Other)
    # $Other may not exist yet; then its nearest folder that does.
    while ($Other -and -not [System.IO.Directory]::Exists($Other)) { $Other = [System.IO.Path]::GetDirectoryName($Other) }
    if (-not $Other) { return $false }
    (Get-FileIdentity -Path $Folder).Serial -eq (Get-FileIdentity -Path $Other).Serial
}

function Assert-Tiny11OutputSpace {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$OutputPath, [Parameter(Mandatory)][string]$TreeDir)
    # An earlier ISO at the output path stays until the new one is finished, so the drive needs room
    # for both. Called before anything is changed: at the end it would cost the whole build.
    #
    # How large the new ISO gets is not known yet. The size of the source stands for it: a build only
    # takes things away, and Fast build, which compresses less, ends near the size of the source.
    # $TreeDir is the folder with the files of the new ISO. They are as large as the ISO itself and
    # still there when it is written, so on the same drive they count too.
    $output = [System.IO.Path]::GetFullPath((Resolve-FullPath -Path $OutputPath))
    if (-not [System.IO.File]::Exists($output)) { return }
    $folder = [System.IO.Path]::GetDirectoryName($output)
    try {
        $need = [double](Get-SourceSize -Source $Source)
        $free = [double](Get-FreeSpace -Folder $folder)
        $sameDrive = Test-SameVolume -Folder $folder -Other $TreeDir
        if ($sameDrive) { $need = 2 * $need }
        if ($free -lt $need) {
            # What the build clears before it writes: the half of an ISO, and the files of an earlier build.
            if ([System.IO.File]::Exists("$output.partial")) { $free += ([System.IO.FileInfo]"$output.partial").Length }
            if ($sameDrive -and [System.IO.Directory]::Exists($TreeDir)) { Get-ChildItem -LiteralPath $TreeDir -Recurse -Force -File -ErrorAction Stop | ForEach-Object { $free += $_.Length } }
        }
    } catch {
        # Not worth stopping a build: without room, the last step fails and the earlier ISO stays.
        Write-Warning "Whether there is room for the new ISO beside the earlier one, '$output', could not be found out: $($_.Exception.GetBaseException().Message.TrimEnd('.')). The earlier one stays until the new one is finished."
        return
    }
    if ($free -ge $need) { return }
    $gb = { param($Bytes, $Round) ([math]::$Round($Bytes / 1GB * 10) / 10).ToString('0.0', [cultureinfo]::InvariantCulture) }
    $why = if ($sameDrive) { ', because the scratch folder is on the same drive' }
    throw "There is not enough room for the new ISO beside the earlier one, '$output', which stays until the new one is finished. The build needs about $(& $gb $need 'Ceiling') GB of free space in '$folder'$why, and there are $(& $gb $free 'Floor') GB. Make room, move or delete the earlier ISO, or choose another output path. Nothing was changed."
}

function Get-Tiny11VolumeForImage {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $DiskImage)
    $DiskImage | Get-Volume
}

function Mount-Tiny11Source {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$InputPath)
    $resolved = Resolve-Tiny11Source -InputPath $InputPath
    if ($resolved.Kind -eq 'DriveLetter') {
        return [pscustomobject]@{ DriveLetter = $resolved.DriveLetter; MountedByUs = $false; IsoPath = $null }
    }
    # An ISO the user mounted before stays the user's: callers that dismount "what we mounted"
    # must not take its drive away.
    $img = Get-DiskImage -ImagePath $resolved.IsoPath -ErrorAction SilentlyContinue
    $mountedByUs = -not ($img -and $img.Attached)
    if ($mountedByUs) { $img = Mount-DiskImage -ImagePath $resolved.IsoPath -PassThru -ErrorAction Stop }
    # v1.0.8 audit WARNING ps-modules A1: poll for drive-letter assignment
    # with 100ms increments up to ~5s ceiling. Mount-DiskImage -PassThru
    # returns as soon as the kernel reports the image attached, but the
    # SCSI bus rescan + drive-letter assignment happens asynchronously.
    # On a busy box, an immediate Get-Volume can return a null DriveLetter.
    $vol = $null
    $deadline = (Get-Date).AddSeconds(5)
    do {
        $vol = Get-Tiny11VolumeForImage -DiskImage $img
        if ($vol -and $vol.DriveLetter) { break }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
    if (-not $vol -or -not $vol.DriveLetter) {
        # The caller gets no result, so it cannot dismount the ISO itself.
        if ($mountedByUs) { Dismount-Tiny11Source -IsoPath $resolved.IsoPath -MountedByUs $true }
        throw "Mount succeeded but no drive letter assigned to $($resolved.IsoPath) within 5 seconds"
    }
    [pscustomobject]@{ DriveLetter = "$($vol.DriveLetter)"; MountedByUs = $mountedByUs; IsoPath = $resolved.IsoPath }
}

function Dismount-Tiny11Source {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$IsoPath,
        [Parameter(Mandatory)][bool]$MountedByUs,
        [bool]$ForceUnmount
    )
    if (-not $MountedByUs -and -not $ForceUnmount) { return }
    if (-not $IsoPath) { return }
    $existing = Get-DiskImage -ImagePath $IsoPath -ErrorAction SilentlyContinue
    if ($existing -and $existing.Attached) { Dismount-DiskImage -ImagePath $IsoPath | Out-Null }
}

function Get-Tiny11SourceImage {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$DriveLetter)
    # The one image file that a build can work on. A second one would be copied into the ISO as it
    # is, and Windows Setup could install that.
    $files = @('install.wim', 'install.esd', 'install.swm' | Where-Object { Test-Path -LiteralPath "${DriveLetter}:\sources\$_" })
    if (-not $files.Count) { throw "Drive ${DriveLetter}: does not contain sources\install.wim or install.esd" }
    if ($files.Count -gt 1) { throw "The source has more than one Windows image in its 'sources' folder: $($files -join ' and '). A build changes only one of them, and the ISO could still install the other, with all its apps. Use an original ISO from Microsoft, or a source with only one of these files." }
    if ($files[0] -eq 'install.swm') { throw "The Windows image of the source is split into parts (sources\install.swm and others), and a build cannot work on those. Use an original ISO from Microsoft, which has one install.wim or install.esd." }
    "${DriveLetter}:\sources\$($files[0])"
}

function Get-Tiny11Editions {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$DriveLetter)
    Get-WindowsImage -ImagePath (Get-Tiny11SourceImage -DriveLetter $DriveLetter)
}

function Resolve-Tiny11ImageIndex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Editions,
        [Parameter(Mandatory)][string]$Edition
    )
    $list = @($Editions)
    $match = @($list | Where-Object { $_.ImageName -ieq $Edition })
    if ($match.Count -eq 0) {
        $known = ($list | ForEach-Object { "$($_.ImageName) (index $($_.ImageIndex))" }) -join '; '
        throw "Edition '$Edition' not found in source. Available editions: $known"
    }
    if ($match.Count -gt 1) {
        throw "Edition '$Edition' matched multiple images (case-insensitive). Use -ImageIndex with the specific index instead."
    }
    [int]$match[0].ImageIndex
}

function Assert-Tiny11ImageIndex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Editions,
        [Parameter(Mandatory)][int]$ImageIndex
    )
    # Called while the editions are at hand, before several GB are copied for an index that
    # the source does not have.
    $list = @($Editions)
    if ($ImageIndex -in @($list | ForEach-Object { [int]$_.ImageIndex })) { return }
    $known = ($list | ForEach-Object { "$($_.ImageName) (index $($_.ImageIndex))" }) -join '; '
    throw "The source has no edition with index $ImageIndex. Available editions: $known"
}

Export-ModuleMember -Function Resolve-Tiny11Source, Assert-Tiny11OutputIsNotSource, Assert-Tiny11IsoOutsideWorkDir, Assert-Tiny11OutputSpace, Move-Tiny11FileOver, Mount-Tiny11Source, Dismount-Tiny11Source, Get-Tiny11SourceImage, Get-Tiny11Editions, Get-Tiny11VolumeForImage, Resolve-Tiny11ImageIndex, Assert-Tiny11ImageIndex
