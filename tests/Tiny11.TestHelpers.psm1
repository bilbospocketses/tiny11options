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
function New-DriveLetter {
    $used = [System.IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1) }
    "$('Z', 'Y', 'X', 'W', 'V', 'U', 'T' | Where-Object { $_ -notin $used } | Select-Object -First 1):"
}
function Invoke-Tool {
    $name, $rest = $args
    $said = & "$name.exe" @rest 2>&1
    if ($LASTEXITCODE) { throw "$name $rest failed, so this row proves nothing: $said" }
}
function New-OtherFolderName {
    param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Folder)
    # Another name for a folder that is there, and what takes it away again. Throws when this PC does not offer it.
    $share = "\\localhost\$($Folder.Substring(0, 1))`$$($Folder.Substring(2))"
    switch ($Kind) {
        'a folder link' {
            $link = "$Folder-link"
            New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path $link -Target $Folder | Out-Null
            return @{ Path = $link; Undo = { [System.IO.Directory]::Delete($link) }.GetNewClosure() }
        }
        'a network path' { return @{ Path = $share; Undo = { } } }
        'a drive made with subst' {
            $drive = New-DriveLetter
            Invoke-Tool subst $drive $Folder
            return @{ Path = "$drive\"; Undo = { & subst.exe $drive /d | Out-Null }.GetNewClosure() }
        }
        'a mapped network drive' {
            $drive = New-DriveLetter
            Invoke-Tool net use $drive $share '/persistent:no'
            return @{ Path = "$drive\"; Undo = { & net.exe use $drive /delete /y | Out-Null }.GetNewClosure() }
        }
    }
    throw "No such kind of name: $Kind"
}
Export-ModuleMember -Function New-DriveLetter, Invoke-Tool, New-OtherFolderName, Invoke-RobocopyStandIn, ConvertTo-PlainPath, Import-Tiny11Module, New-TempScratchDir, Remove-TempScratchDir
