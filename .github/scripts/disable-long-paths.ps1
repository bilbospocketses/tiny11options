#Requires -Version 7.0
<#
.SYNOPSIS
Gives the runner the 260-character path limit of a user's PC, and fails if that did not work.

.DESCRIPTION
GitHub's Windows runners have LongPathsEnabled = 1. Windows itself comes with 0, so a test that
uses a long path passes on the runner and proves nothing about a user's PC. A process reads the
value when it starts: run this before the test processes are started.
#>
$ErrorActionPreference = 'Stop'

$key  = 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem'
$name = 'LongPathsEnabled'
Write-Host "$name was $((Get-ItemProperty -LiteralPath $key).$name)"
Set-ItemProperty -LiteralPath $key -Name $name -Value 0 -Type DWord

$item  = Get-Item -LiteralPath $key
$value = $item.GetValue($name)
if ($null -eq $value -or $item.GetValueKind($name) -ne 'DWord' -or $value -ne 0) {
    Write-Output "$name is '$value' after it was set to 0. The long-path tests would not show what happens on a user's PC."
    [System.Environment]::Exit(1)
}
Write-Output "$name is 0, the default of a user's PC."
[System.Environment]::Exit(0)
