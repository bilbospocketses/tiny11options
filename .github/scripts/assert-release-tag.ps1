#Requires -Version 7.0
<#
.SYNOPSIS
Fails unless a release tag belongs to the code it points at.

.DESCRIPTION
Clients update to whatever version the tag names and cannot be taken back, so a tag pushed on the
wrong commit ships old code under a new number. Three checks:
  - the tag is v<Version>, or v<Version>-<suffix> for a test release (release.yml publishes a
    suffixed tag only as a draft prerelease);
  - launcher/app.manifest carries the same version;
  - the commit is on origin/main (needs the full history: fetch-depth 0).
#>
param(
    [Parameter(Mandatory)][string]$Tag,
    [string]$RepoRoot = (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
)
$ErrorActionPreference = 'Stop'

$project  = [xml](Get-Content -LiteralPath (Join-Path $RepoRoot 'launcher/tiny11options.Launcher.csproj') -Raw)
$version  = $project.SelectSingleNode('/Project/PropertyGroup/Version').InnerText
$manifest = [xml](Get-Content -LiteralPath (Join-Path $RepoRoot 'launcher/app.manifest') -Raw)
$manifestVersion = $manifest.assembly.assemblyIdentity.version

$problems = @()
if ($Tag -notmatch "^v$([regex]::Escape($version))(-[0-9A-Za-z][0-9A-Za-z.-]*)?$") {
    $problems += "Tag '$Tag' does not match <Version> $version in launcher/tiny11options.Launcher.csproj."
}
if ($manifestVersion -ne "$version.0") {
    $problems += "launcher/app.manifest has version $manifestVersion, expected $version.0."
}
& git -C $RepoRoot merge-base --is-ancestor HEAD origin/main
if ($LASTEXITCODE -eq 1) { $problems += 'The tagged commit is not on origin/main.' }
elseif ($LASTEXITCODE -ne 0) { $problems += "git could not compare the commit with origin/main (exit $LASTEXITCODE)." }

if ($problems) {
    $problems | Write-Output
    [System.Environment]::Exit(1)
}
Write-Output "Tag $Tag matches version $version, and its commit is on origin/main."
[System.Environment]::Exit(0)
