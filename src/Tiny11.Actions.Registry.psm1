Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot/Tiny11.Hives.psm1" -Force -DisableNameChecking -Global

function Invoke-RegistryAction {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Action, [Parameter(Mandatory)][string]$ScratchDir)

    $mountKey = Get-Tiny11HiveMountKey -Hive $Action.hive
    $fullKey  = "$mountKey\$($Action.key)"

    switch ($Action.op) {
        'set' {
            # Pre-escape embedded " for reg.exe. Windows PowerShell 5.1's legacy
            # native-command argument passing does NOT auto-escape inner quotes,
            # so a value like `{"pinnedList": [{}]}` reaches reg.exe with the
            # quotes consumed as argument delimiters and the stored value
            # becomes `{pinnedList: [{}]}`. PS 7+'s Standard mode handles this,
            # but tiny11maker.ps1:91-112 blocks pwsh and forces PS 5.1.
            # Verified empirically: post-build offline SOFTWARE hive read
            # confirms quoted form lands intact after this escape is applied.
            $regValue = ([string]$Action.value) -replace '"', '\"'
            Invoke-RegCommand 'add' $fullKey '/v' $Action.name '/t' $Action.valueType '/d' $regValue '/f' | Out-Null
        }
        'remove' {
            # An absent key is a no-op. Ask first: the error text of `reg delete` is localized.
            if ((Invoke-Tiny11RegExe 'query' $fullKey).ExitCode -eq 0) { Invoke-RegCommand 'delete' $fullKey '/f' | Out-Null }
        }
        default { throw "Invalid registry op: $($Action.op)" }
    }
}

function Get-Tiny11RegistryOnlineCommand {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Action)

    if ($Action.hive -eq 'COMPONENTS') {
        throw "COMPONENTS hive cleanup not supported online (action key: $($Action.key))"
    }

    $hivePrefix = switch ($Action.hive) {
        'SOFTWARE' { 'HKLM:\Software' }
        'SYSTEM'   { 'HKLM:\SYSTEM' }
        'DEFAULT'  { 'HKU:\.DEFAULT' }
        'NTUSER'   { $null }   # signals fan-out path below
        default    { throw "Unknown registry hive: $($Action.hive)" }
    }

    $isNtUser = ($Action.hive -eq 'NTUSER')

    switch ($Action.op) {
        'set' {
            $type = switch ($Action.valueType) {
                'REG_DWORD'     { 'DWord' }
                'REG_QWORD'     { 'QWord' }
                'REG_SZ'        { 'String' }
                'REG_EXPAND_SZ' { 'ExpandString' }
                'REG_BINARY'    { 'Binary' }
                'REG_MULTI_SZ'  { 'MultiString' }
                default         { throw "Unknown registry valueType: $($Action.valueType)" }
            }
            $parsedValue = switch ($Action.valueType) {
                'REG_DWORD'    { [int]   $Action.value }
                'REG_QWORD'    { [long]  $Action.value }
                'REG_BINARY'   { ,([byte[]] (-split ($Action.value) | ForEach-Object { [Convert]::ToByte($_, 16) })) }
                'REG_MULTI_SZ' { ,([string[]] ($Action.value -split '\|')) }
                default        { [string]$Action.value }
            }

            if ($isNtUser) {
                ,([pscustomobject]@{
                    Kind = 'Set-RegistryValueForAllUsers'
                    Args = [ordered]@{ RelativeKeyPath = $Action.key; Name = $Action.name; Type = $type; Value = $parsedValue }
                    Description = "Set HKU:*\$($Action.key)!$($Action.name) = $($Action.value) (per-user, all loaded SIDs + tiny11_default hive when mounted)"
                })
            } else {
                ,([pscustomobject]@{
                    Kind = 'Set-RegistryValue'
                    Args = [ordered]@{ KeyPath = "$hivePrefix\$($Action.key)"; Name = $Action.name; Type = $type; Value = $parsedValue }
                    Description = "Set $hivePrefix\$($Action.key)!$($Action.name) = $($Action.value)"
                })
            }
        }
        'remove' {
            if ($isNtUser) {
                ,([pscustomobject]@{
                    Kind = 'Remove-RegistryKeyForAllUsers'
                    Args = [ordered]@{ RelativeKeyPath = $Action.key }
                    Description = "Remove HKU:*\$($Action.key) (per-user, all loaded SIDs + tiny11_default hive when mounted)"
                })
            } else {
                ,([pscustomobject]@{
                    Kind = 'Remove-RegistryKey'
                    Args = [ordered]@{ KeyPath = "$hivePrefix\$($Action.key)" }
                    Description = "Remove $hivePrefix\$($Action.key)"
                })
            }
        }
        default { throw "Invalid registry op: $($Action.op)" }
    }
}

# A11-I3 (v1.0.3): pattern-driven enumeration for catalog action type
# `registry-pattern-zero`. Replaces the maintenance burden of hardcoding every
# `SubscribedContent-NNNNNNEnabled` ID Microsoft pushes via CUs -- one catalog
# entry now covers the whole family at offline-build time AND in the post-boot
# cleanup script.
#
# Action shape: { type='registry-pattern-zero', hive='NTUSER',
#                 key='Software\Microsoft\...\ContentDeliveryManager',
#                 namePattern='SubscribedContent-*Enabled',
#                 valueType='REG_DWORD' }
#
# Restrictions: NTUSER hive only (the use case is per-user CDM-style values
# that fan out across loaded SIDs + the default-user hive). Value type must be
# REG_DWORD or REG_QWORD (the action always writes the literal `0`; non-numeric
# value types would need an explicit "value to set" parameter we don't have).
function Invoke-RegistryPatternZeroAction {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Action, [Parameter(Mandatory)][string]$ScratchDir)

    if ($Action.hive -ne 'NTUSER') {
        throw "registry-pattern-zero only supports NTUSER hive (got: $($Action.hive))"
    }
    if ($Action.valueType -notin @('REG_DWORD', 'REG_QWORD')) {
        throw "registry-pattern-zero only supports REG_DWORD / REG_QWORD value types (got: $($Action.valueType))"
    }
    if ([string]::IsNullOrWhiteSpace($Action.namePattern)) {
        throw "registry-pattern-zero requires a non-empty namePattern"
    }

    $mountKey = Get-Tiny11HiveMountKey -Hive $Action.hive       # native reg.exe form: HKLM\zNTUSER
    $fullKey  = "$mountKey\$($Action.key)"                       # HKLM\zNTUSER\<key>

    # Enumerate matching value names via reg.exe (Get-Tiny11RegValueNames), NEVER the .NET
    # registry provider. Through v1.0.29 this used Test-Path + Get-Item on the
    # "HKLM:\z<hive>\..." provider drive; the provider caches an in-process RegistryKey
    # handle to the loaded offline NTUSER hive that survives `reg unload` and locks the
    # mount at Dismount-WindowsImage -Save ("being used by another process" -- the build
    # break this fixes). reg.exe runs in a child process whose handle dies on exit, so
    # nothing in the long-lived build process ever holds the hive open -- the reg.exe-only
    # pattern of upstream tiny11builder and Microsoft's offline-servicing docs. An absent
    # key yields no names (reg query exit 1): the legitimate no-op for source ISOs that
    # ship without the CDM key (B1: reg query also avoids the PSObject metadata pollution
    # that the old Get-ItemProperty | Get-Member form had to filter out).
    $names = Get-Tiny11RegValueNames -Key $fullKey -NamePattern $Action.namePattern

    foreach ($name in $names) {
        Invoke-RegCommand 'add' $fullKey '/v' $name '/t' $Action.valueType '/d' '0' '/f' | Out-Null
    }
}

function Get-Tiny11RegistryPatternZeroOnlineCommand {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Action)

    if ($Action.hive -ne 'NTUSER') {
        throw "registry-pattern-zero only supports NTUSER hive (got: $($Action.hive))"
    }
    if ($Action.valueType -notin @('REG_DWORD', 'REG_QWORD')) {
        throw "registry-pattern-zero only supports REG_DWORD / REG_QWORD value types (got: $($Action.valueType))"
    }
    if ([string]::IsNullOrWhiteSpace($Action.namePattern)) {
        throw "registry-pattern-zero requires a non-empty namePattern"
    }

    $type = switch ($Action.valueType) {
        'REG_DWORD' { 'DWord' }
        'REG_QWORD' { 'QWord' }
    }

    ,([pscustomobject]@{
        Kind = 'Set-RegistryValuePatternToZeroForAllUsers'
        Args = [ordered]@{ RelativeKeyPath = $Action.key; NamePattern = $Action.namePattern; Type = $type }
        Description = "Zero HKU:*\$($Action.key)!<$($Action.namePattern)> (per-user, all loaded SIDs + tiny11_default; pattern-driven enumeration at runtime)"
    })
}

Export-ModuleMember -Function Invoke-RegistryAction, Get-Tiny11RegistryOnlineCommand, Invoke-RegistryPatternZeroAction, Get-Tiny11RegistryPatternZeroOnlineCommand
