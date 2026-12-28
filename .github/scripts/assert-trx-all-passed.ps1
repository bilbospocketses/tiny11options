#Requires -Version 7.0
<#
.SYNOPSIS
Fails unless every test in a .trx file passed, and there was at least one.

.DESCRIPTION
`dotnet test` exits 0 when a test is skipped. This reads each result: the summary's own
notExecuted counter stays 0 for a skipped test, so it cannot be used.
#>
param([Parameter(Mandatory)][string]$Path)
$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $Path)) {
    Write-Output "No test results at $Path."
    [System.Environment]::Exit(1)
}
$trx = New-Object System.Xml.XmlDocument
$trx.Load((Resolve-Path -LiteralPath $Path).ProviderPath)
$results = @($trx.GetElementsByTagName('UnitTestResult'))
$bad = @($results | Where-Object { $_.GetAttribute('outcome') -ne 'Passed' })
$bad | ForEach-Object { Write-Output "NOT PASSED ($($_.GetAttribute('outcome'))): $($_.GetAttribute('testName'))" }
Write-Output "$($results.Count - $bad.Count) of $($results.Count) xUnit tests passed."
[System.Environment]::Exit($(if ($bad.Count -gt 0 -or $results.Count -eq 0) { 1 } else { 0 }))
