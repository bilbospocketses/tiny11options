Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot/Tiny11.Hives.psm1" -Force -DisableNameChecking -Global

function Write-OwnershipFailure {
    param([string]$Tool, [string]$Path, $Result)
    # Not fatal: one folder that stays locked must not end the build. The caller's Remove-Item
    # shows whether it mattered.
    if ($Result.ExitCode -ne 0) { Write-Warning "$Tool on '$Path' failed (exit $($Result.ExitCode)): $($Result.Output | Select-Object -Last 1)" }
}

function Invoke-Takeown {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [bool]$Recurse)
    # /A gives the files to the Administrators group, which Invoke-Icacls then grants access.
    $takeownArgs = @('/F', $Path, '/A')
    if ($Recurse) { $takeownArgs += @('/R', '/D', (Get-Tiny11TakeownYes)) }
    Write-OwnershipFailure -Tool 'takeown' -Path $Path -Result (Invoke-Tiny11HostTool -Name 'takeown.exe' -Arguments $takeownArgs)
}

function Invoke-Icacls {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    # The Administrators group by its SID: its name is localized.
    Write-OwnershipFailure -Tool 'icacls' -Path $Path -Result (Invoke-Tiny11HostTool -Name 'icacls.exe' -Arguments @($Path, '/grant', '*S-1-5-32-544:(F)', '/T', '/C'))
}

function Invoke-FilesystemAction {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Action, [Parameter(Mandatory)][string]$ScratchDir)

    $full = Join-Path $ScratchDir $Action.path
    if (-not (Test-Path -LiteralPath $full)) { return }

    if ($Action.op -eq 'takeown-and-remove') {
        Invoke-Takeown -Path $full -Recurse:([bool]$Action.recurse)
        Invoke-Icacls -Path $full
    } elseif ($Action.op -ne 'remove') {
        throw "Invalid filesystem op: $($Action.op)"
    }

    if ($Action.recurse) { Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction SilentlyContinue }
    else                 { Remove-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue }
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

Export-ModuleMember -Function Invoke-FilesystemAction, Invoke-Takeown, Invoke-Icacls, Get-Tiny11FilesystemOnlineCommand
