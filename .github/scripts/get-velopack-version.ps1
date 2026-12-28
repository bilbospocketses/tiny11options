#Requires -Version 7.0
<#
.SYNOPSIS
Prints the Velopack version the launcher is built with.

.DESCRIPTION
The vpk tool that packs a release must not be older than the Velopack library inside it. Dependabot
moves the library and cannot see a version written in a workflow, so release.yml has none: it
installs the vpk of the version printed here.
#>
param([string]$RepoRoot = (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
$ErrorActionPreference = 'Stop'

$project = [xml](Get-Content -LiteralPath (Join-Path $RepoRoot 'launcher/tiny11options.Launcher.csproj') -Raw)
$node = $project.SelectSingleNode("//PackageReference[@Include='Velopack']")
if (-not $node -or -not $node.GetAttribute('Version')) { throw 'No Velopack PackageReference with a Version in launcher/tiny11options.Launcher.csproj.' }
$node.GetAttribute('Version')
