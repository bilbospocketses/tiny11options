Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot/Tiny11.Hives.psm1" -Force -DisableNameChecking -Global

function Write-OwnershipFailure {
    param([string]$Tool, [string]$Path, $Result)
    # Not fatal: one folder that stays locked must not end the build. The caller's Remove-Item
    # shows whether it mattered.
    if ($Result.ExitCode -ne 0) { Write-Warning "$Tool on '$(Get-Tiny11RealPath -Text $Path)' failed (exit $($Result.ExitCode)): $($Result.Output | Select-Object -Last 1)" }
}

function Invoke-Takeown {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [bool]$Recurse)
    # /A gives the files to the Administrators group, which Invoke-Icacls then grants access.
    # -Recurse only after Remove-Tiny11FolderLink; /SKIPSL (do not follow links) is the second
    # line of defense.
    $takeownArgs = @('/F', $Path, '/A')
    if ($Recurse) { $takeownArgs += @('/R', '/SKIPSL', '/D', (Get-Tiny11TakeownYes)) }
    Write-OwnershipFailure -Tool 'takeown' -Path $Path -Result (Invoke-Tiny11HostTool -Name 'takeown.exe' -Arguments $takeownArgs)
}

function Invoke-Icacls {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [bool]$Recurse)
    # The Administrators group by its SID: its name is localized. -Recurse and /L as above.
    $icaclsArgs = @($Path, '/grant', '*S-1-5-32-544:(F)')
    if ($Recurse) { $icaclsArgs += @('/T', '/L') }
    Write-OwnershipFailure -Tool 'icacls' -Path $Path -Result (Invoke-Tiny11HostTool -Name 'icacls.exe' -Arguments ($icaclsArgs + '/C'))
}

function Test-LinkItem {
    param([Parameter(Mandatory)] $Item)
    # Every folder that is a reparse point counts, and symbolic links to files. Other reparse
    # files, compressed ones for example, are files like any other.
    if (-not ($Item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { return $false }
    ($Item -is [System.IO.DirectoryInfo]) -or $Item.LinkType -eq 'SymbolicLink'
}

function Remove-LinkItem {
    param([Parameter(Mandatory)] $Item)
    # Delete() of a link removes the link itself. Windows refuses it for a read-only folder.
    if ($Item.Attributes -band [System.IO.FileAttributes]::ReadOnly) { $Item.Attributes = $Item.Attributes -band -bnot [System.IO.FileAttributes]::ReadOnly }
    $Item.Delete()
}

function Get-FolderItem {
    param([Parameter(Mandatory)][string]$Path)
    # Windows PowerShell can stop at about 260 characters, and a mounted image has files beyond
    # that when the scratch folder is a few levels deep. The \\?\ form of a path has no such
    # limit; it is the second try only, and what it returns stays in that form.
    try { @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop) }
    catch {
        $first = $_
        if ($Path -notmatch '^[A-Za-z]:\\') { throw }
        try { @(Get-ChildItem -LiteralPath "\\?\$Path" -Force -ErrorAction Stop) } catch { throw $first }
    }
}

function Get-Tiny11LongestPath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    # The length of the longest path in a folder, to compare with 260. A folder counts 12 more:
    # Windows wants room for a short file name in it. Only after Remove-Tiny11FolderLink.
    $longest = 0
    $folders = New-Object System.Collections.Generic.Stack[string]
    $folders.Push($Path)
    while ($folders.Count) {
        foreach ($item in Get-FolderItem -Path $folders.Pop()) {
            $length = ($item.FullName -replace '^\\\\\?\\', '').Length
            if ($item -is [System.IO.DirectoryInfo]) { $folders.Push($item.FullName); $length += 12 }
            if ($length -gt $longest) { $longest = $length }
        }
    }
    $longest
}

function Remove-Tiny11FolderLink {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    # Goes first before anything recursive: takeown /R, icacls /T, Remove-Item -Recurse or a
    # recursive copy. A Windows image holds links with absolute targets, such as
    # Users\All Users -> C:\ProgramData, and on the build PC those are its own folders.
    #
    # Walks the whole tree without entering a link, and removes every link in it. When this
    # returns, it has seen every folder and there is no link left; otherwise it throws. A
    # folder that cannot be listed might hide a link, so it is taken over, that one folder
    # only, and listed again.
    $own = {
        param($Folder)
        $plain = $Folder -replace '^\\\\\?\\', ''     # takeown does not document the \\?\ form
        Invoke-Takeown -Path $plain -Recurse $false; Invoke-Icacls -Path $plain -Recurse $false
    }

    $root = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (Test-LinkItem -Item $root) { Remove-LinkItem -Item $root; return }
    if ($root -isnot [System.IO.DirectoryInfo]) { return }

    $folders = New-Object System.Collections.Generic.Stack[string]
    $folders.Push($root.FullName)
    while ($folders.Count) {
        $folder = $folders.Pop()
        try { $items = @(Get-FolderItem -Path $folder) }
        catch {
            & $own $folder
            try { $items = @(Get-FolderItem -Path $folder) }
            catch { throw "The folder '$folder' cannot be listed, and it could hold a link to a folder of this PC: $($_.Exception.Message)" }
        }
        foreach ($item in $items) {
            if (Test-LinkItem -Item $item) {
                try { Remove-LinkItem -Item $item }
                catch {
                    & $own $folder
                    try { Remove-LinkItem -Item $item }
                    catch { throw "The link '$($item.FullName)' cannot be removed: $($_.Exception.Message)" }
                }
            }
            elseif ($item -is [System.IO.DirectoryInfo]) { $folders.Push($item.FullName) }
        }
    }
}

function Invoke-FilesystemAction {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Action, [Parameter(Mandatory)][string]$ScratchDir)

    $full = Join-Path $ScratchDir $Action.path
    if ($Action.op -notin 'remove', 'takeown-and-remove') { throw "Invalid filesystem op: $($Action.op)" }
    Assert-Tiny11InsideImage -ImageRoot $ScratchDir -Path $full
    if (-not (Test-Path -LiteralPath $full)) { return }

    $delete = {
        param($Item)
        # For a single file too: through a link, takeown and icacls would change a file of this PC.
        Remove-Tiny11FolderLink -Path $Item     # throws when a link could be left, and that ends the build
        if (-not (Test-Path -LiteralPath $Item)) { return }     # it was a link itself
        if ($Action.op -eq 'takeown-and-remove') {
            Invoke-Takeown -Path $Item -Recurse ([bool]$Action.recurse)
            Invoke-Icacls -Path $Item -Recurse ([bool]$Action.recurse)
        }
        Remove-Item -LiteralPath $Item -Recurse:([bool]$Action.recurse) -Force -ErrorAction SilentlyContinue
    }
    if ($Action.recurse) { Use-Tiny11ShortPath -Path $full -Script $delete } else { & $delete $full }
    if (Test-Path -LiteralPath $full) { Write-Warning "'$($Action.path)' could not be removed from the image." }
}

function Get-Tiny11FilesystemOnlineCommand {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Action)

    $kind = switch ($Action.op) {
        'remove'              { 'Remove-PathIfPresent' }
        'takeown-and-remove'  { 'Remove-PathWithOwnership' }
        default               { throw "Invalid filesystem op: $($Action.op)" }
    }

    ,([pscustomobject]@{
        Kind        = $kind
        Args        = [ordered]@{ Path = '$env:SystemDrive\' + $Action.path; Recurse = [bool]$Action.recurse }
        Description = "$kind '$($Action.path)'" + $(if ([bool]$Action.recurse) { ' (recurse)' } else { '' })
    })
}

Export-ModuleMember -Function Invoke-FilesystemAction, Invoke-Takeown, Invoke-Icacls, Remove-Tiny11FolderLink, Get-Tiny11LongestPath, Get-Tiny11FilesystemOnlineCommand
