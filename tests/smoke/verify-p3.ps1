# This script decides nothing by itself: it writes what it finds to a text file, for a person to compare with
# each "Expected" line. It always ends with exit code 0, so exit code 0 is no pass.
$out = 'C:\Temp\p3-opportunistic.txt'
Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue

function Section($name, $expected) {
    Add-Content -LiteralPath $out -Value ''
    Add-Content -LiteralPath $out -Value "=== $name ==="
    Add-Content -LiteralPath $out -Value "--- $expected ---"
    Add-Content -LiteralPath $out -Value ''
}

function Cmd($label, $scriptBlock) {
    Add-Content -LiteralPath $out -Value "> $label"
    $result = & $scriptBlock 2>&1
    if ($null -ne $result -and ($result | Measure-Object).Count -gt 0) {
        $result | Out-String -Stream | ForEach-Object { Add-Content -LiteralPath $out -Value $_ }
    } else {
        Add-Content -LiteralPath $out -Value '(empty result)'
    }
    Add-Content -LiteralPath $out -Value ''
}

# Writes PASS or FAIL for "this scheduled task must not exist". Only a not-found answer is a pass.
function Assert-NoTask($path, $name) {
    try {
        $found = @(Get-ScheduledTask -TaskPath $path -TaskName $name -ErrorAction Stop)
        $line = "FAIL: $path$name exists (state: $($found[0].State))"
    } catch {
        $line = if ($_.CategoryInfo.Category -eq 'ObjectNotFound') { "PASS: no task $path$name" }
                else { "FAIL: could not ask for $path$name ($($_.Exception.Message))" }
    }
    Add-Content -LiteralPath $out -Value $line
}

Section 'Test 1: catalog entries applied at build time' 'Expected: first 3 = 0x0, AutoDownload = 0x2'
Cmd 'RotatingLockScreenEnabled' { reg query 'HKCU\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' /v RotatingLockScreenEnabled }
Cmd 'RotatingLockScreenOverlayEnabled' { reg query 'HKCU\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' /v RotatingLockScreenOverlayEnabled }
Cmd 'SlideshowEnabled' { reg query 'HKCU\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' /v SlideshowEnabled }
Cmd 'WindowsStore AutoDownload' { reg query 'HKLM\Software\Policies\Microsoft\WindowsStore' /v AutoDownload }

Section 'Test 2: BingNews state on a -NoPostBootCleanup install' 'Expected: PRESENT (Windows re-stages provisioned-appx; cleanup task is the actual enforcement; -NoPostBootCleanup means no enforcement, so re-staged BingNews stays)'
Cmd 'Get-AppxProvisionedPackage BingNews' { Get-AppxProvisionedPackage -Online | Where-Object DisplayName -like 'Microsoft.BingNews*' | Format-List DisplayName, PackageName }

Section 'Test 3: Edge removed at build (filesystem action path)' 'Expected: False'
Cmd 'Test-Path msedge.exe' { Test-Path 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe' }

Section 'Test 4: no Post-Boot Cleanup task on a -NoPostBootCleanup build' 'Expected: PASS'
Assert-NoTask '\tiny11options\' 'Post-Boot Cleanup'

Section 'Test 5: telemetry tasks on a build without the cleanup task' 'For the record, no pass or fail: the build removes these tasks from the image, but Windows can add them again after installation, and only the cleanup task would unregister them'
Cmd 'CEIP and QueueReporting tasks' { Get-ScheduledTask -TaskPath '\Microsoft\Windows\Customer Experience Improvement Program\', '\Microsoft\Windows\Windows Error Reporting\' -ErrorAction SilentlyContinue | Format-Table -AutoSize TaskPath, TaskName, State }

Write-Host ''
Write-Host "Done. Output written to $out"
Write-Host "Run: type $out  (or open in Notepad to copy/paste)"
Write-Host 'Compare each result with its "Expected" line. This script decides nothing by itself: exit code 0 is no pass.'
