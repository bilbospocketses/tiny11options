Set-StrictMode -Version 3.0

function Import-Tiny11Module {
    param([Parameter(Mandatory)][string]$Name)
    $modulePath = "$PSScriptRoot/../src/$Name.psm1"
    if (-not (Test-Path $modulePath)) { throw "Module not found: $modulePath" }
    Import-Module $modulePath -Force -DisableNameChecking -Global
}
function New-TempScratchDir {
    $tmp = Join-Path $env:TEMP "tiny11test-$([guid]::NewGuid())"
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    $tmp
}
function Remove-TempScratchDir {
    param([Parameter(Mandatory)][string]$Path)
    if (Test-Path $Path) { Remove-Item -Recurse -Force $Path -ErrorAction SilentlyContinue }
}
function ConvertTo-PlainPath {
    param([Parameter(Mandatory)] $Path)     # untyped: -LiteralPath arrives as an array of one
    # For a stand-in that decides by path: the code under test also uses the \\?\ form of the same path.
    "$Path" -replace '^\\\\\?\\', ''
}
function Invoke-RobocopyStandIn {
    param([Parameter(Mandatory)][string[]]$Arguments)
    # What `robocopy <from> <to> /E` does, for tests on a PC without it.
    New-Item -ItemType Directory -Force -Path $Arguments[1] | Out-Null
    Get-ChildItem -LiteralPath $Arguments[0] -Force | Copy-Item -Destination $Arguments[1] -Recurse -Force
    [pscustomobject]@{ ExitCode = 1; Output = '' }     # 1: files were copied
}
Export-ModuleMember -Function Invoke-RobocopyStandIn, ConvertTo-PlainPath, Import-Tiny11Module, New-TempScratchDir, Remove-TempScratchDir
