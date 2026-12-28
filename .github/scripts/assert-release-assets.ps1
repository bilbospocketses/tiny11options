#Requires -Version 7.0
<#
.SYNOPSIS
Fails unless vpk produced exactly one, non-empty, of each file a release must carry, and the full
package has the license files beside the app.

.DESCRIPTION
The upload lists its files by wildcard, and a wildcard that matches nothing is no error. Releases
v1.0.0 to v1.0.3 went out without releases.win.json that way, and their clients never saw an update.
#>
param([Parameter(Mandatory)][string]$Path)
$ErrorActionPreference = 'Stop'

$problems = @(foreach ($pattern in '*-full.nupkg', '*Setup.exe', 'RELEASES', 'releases.*.json') {
    $files = @(Get-ChildItem -LiteralPath $Path -File | Where-Object { $_.Name -like $pattern })
    if ($files.Count -ne 1) { "Expected exactly one $pattern in ${Path}, found $($files.Count): $($files.Name -join ', ')" }
    elseif ($files[0].Length -eq 0) { "$($files[0].Name) is empty." }
    else { Write-Host "$pattern -> $($files[0].Name) ($($files[0].Length) bytes)" }
})
if (-not $problems) {
    $package = (Get-ChildItem -LiteralPath $Path -File -Filter '*-full.nupkg').FullName
    $zip = [System.IO.Compression.ZipFile]::OpenRead($package)
    try {
        $problems = @(foreach ($file in 'lib/app/LICENSE', 'lib/app/THIRD-PARTY-NOTICES.md') {
            $entry = $zip.GetEntry($file)
            if (-not $entry -or $entry.Length -eq 0) { "$file is missing or empty in $package" }
            else { Write-Host "$file ($($entry.Length) bytes)" }
        })
    } finally { $zip.Dispose() }
}
if ($problems) {
    $problems | Write-Output
    [System.Environment]::Exit(1)
}
[System.Environment]::Exit(0)
