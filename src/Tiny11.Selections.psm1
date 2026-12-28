Set-StrictMode -Version Latest

function New-Tiny11Selections {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Catalog,
        [hashtable]$Overrides = @{}
    )
    # An ID the catalog does not have is a typing error or an item that was renamed. Ignoring it would remove an item
    # that the profile says to keep.
    $known = @($Catalog.Items | ForEach-Object { $_.id })
    $unknown = @($Overrides.Keys | Where-Object { $_ -notin $known } | Sort-Object)
    if ($unknown.Count -gt 0) { throw "Profile names items that are not in the catalog: $($unknown -join ', ')" }
    $result = @{}
    foreach ($item in $Catalog.Items) {
        $state = if ($Overrides.ContainsKey($item.id)) { $Overrides[$item.id] } else { $item.default }
        if ($state -notin 'apply','skip') {
            throw "Selection state for '$($item.id)' must be 'apply' or 'skip', got: $state"
        }
        $result[$item.id] = [pscustomobject]@{ ItemId = $item.id; State = $state }
    }
    $result
}

function Resolve-Tiny11Selections {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Catalog,
        [Parameter(Mandatory)][hashtable]$Selections
    )
    $pinnedBy = @{}
    foreach ($item in $Catalog.Items) {
        if ($Selections[$item.id].State -eq 'skip') {
            foreach ($dep in $item.runtimeDepsOn) {
                if (-not $pinnedBy.ContainsKey($dep)) { $pinnedBy[$dep] = @() }
                $pinnedBy[$dep] += $item.id
            }
        }
    }
    $resolved = @{}
    foreach ($item in $Catalog.Items) {
        $userState = $Selections[$item.id].State
        $locked = $pinnedBy.ContainsKey($item.id)
        $effective = if ($locked) { 'skip' } else { $userState }
        $resolved[$item.id] = [pscustomobject]@{
            ItemId = $item.id; UserState = $userState
            EffectiveState = $effective; Locked = $locked
            LockedBy = if ($locked) { $pinnedBy[$item.id] } else { @() }
        }
    }
    $resolved
}

function Write-Tiny11WholeFile {
    # Beside the old file, to the disk, and only then in its place: when the PC stops in the middle, the old one is still there.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [System.Text.Encoding]$Encoding = [System.Text.UTF8Encoding]::new($false)
    )
    # .NET does not know PowerShell's current folder.
    $target    = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $temporary = Join-Path ([System.IO.Path]::GetDirectoryName($target)) ".tiny11-$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $stream = [System.IO.FileStream]::new($temporary, [System.IO.FileMode]::CreateNew)
        try {
            foreach ($bytes in $Encoding.GetPreamble(), $Encoding.GetBytes($Text)) { $stream.Write($bytes, 0, $bytes.Length) }
            $stream.Flush($true)
        } finally { $stream.Dispose() }
        # Windows refuses this while another program, such as a virus scanner, has the old file open for a moment.
        for ($attempt = 1; ; $attempt++) {
            try {
                if ([System.IO.File]::Exists($target)) { [System.IO.File]::Replace($temporary, $target, [NullString]::Value) }
                else { [System.IO.File]::Move($temporary, $target) }
                break
            } catch {
                if ($attempt -ge 10) { throw }
                Start-Sleep -Milliseconds 100
            }
        }
    } catch {
        if ([System.IO.File]::Exists($temporary)) { [System.IO.File]::Delete($temporary) }
        throw
    }
}

function Export-Tiny11Selections {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Selections,
        [Parameter(Mandatory)] $Catalog,
        [Parameter(Mandatory)][string]$Path
    )
    $diverged = @{}
    foreach ($item in $Catalog.Items) {
        if ($Selections[$item.id].State -ne $item.default) {
            $diverged[$item.id] = $Selections[$item.id].State
        }
    }
    $payload = [ordered]@{ version = 1; selections = $diverged }
    $json = $payload | ConvertTo-Json -Depth 5
    Write-Tiny11WholeFile -Path $Path -Text "$json`r`n" -Encoding ([System.Text.UTF8Encoding]::new($true))
}

function Import-Tiny11Selections {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)] $Catalog
    )
    if (-not (Test-Path -LiteralPath $Path)) { throw "Profile file not found: $Path" }
    $obj = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    if ($obj.version -ne 1) { throw "Profile version unsupported: $($obj.version)" }
    $overrides = @{}
    if ($obj.PSObject.Properties.Name -contains 'selections') {
        foreach ($p in $obj.selections.PSObject.Properties) { $overrides[$p.Name] = $p.Value }
    }
    New-Tiny11Selections -Catalog $Catalog -Overrides $overrides
}

Export-ModuleMember -Function New-Tiny11Selections, Resolve-Tiny11Selections, Export-Tiny11Selections, Import-Tiny11Selections, Write-Tiny11WholeFile
