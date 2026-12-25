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
            try { Invoke-RegCommand 'delete' $fullKey '/f' | Out-Null }
            catch { if ($_.Exception.Message -notmatch 'unable to find') { throw } }
        }
        default { throw "Invalid registry op: $($Action.op)" }
    }
}

function ConvertTo-OnlineRegistryValue {
    # Reads a catalog value the way reg.exe reads the same text in the offline build, so both
    # passes write the same data: DWORD and QWORD are unsigned, in decimal or 0x hex; BINARY is
    # hex pairs (spaces between them are allowed); MULTI_SZ is separated by \0.
    # Set-ItemProperty wants the signed Int32/Int64 with the same bits.
    param([Parameter(Mandatory)][string]$ValueType, [AllowEmptyString()][string]$Value)
    try {
        switch ($ValueType) {
            'REG_DWORD' {
                $number = if ($Value -match '^0x') { [Convert]::ToUInt32($Value, 16) } else { [uint32]::Parse($Value) }
                return [BitConverter]::ToInt32([BitConverter]::GetBytes($number), 0)
            }
            'REG_QWORD' {
                $number = if ($Value -match '^0x') { [Convert]::ToUInt64($Value, 16) } else { [uint64]::Parse($Value) }
                return [BitConverter]::ToInt64([BitConverter]::GetBytes($number), 0)
            }
            'REG_BINARY' {
                $hex = $Value -replace '\s', ''
                if ($hex.Length % 2) { throw 'odd number of hex digits' }
                $bytes = New-Object byte[] ($hex.Length / 2)
                for ($i = 0; $i -lt $bytes.Length; $i++) { $bytes[$i] = [Convert]::ToByte($hex.Substring(2 * $i, 2), 16) }
                return , $bytes
            }
            'REG_MULTI_SZ' { return , [string[]]($Value -split '\\0') }
            default        { return $Value }
        }
    } catch {
        throw "'$Value' is not a valid $ValueType value: $($_.Exception.Message)"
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

    # The catalog names ControlSet001, the only set an offline image has. A running Windows can be
    # on another number, and CurrentControlSet always points at the one in use.
    $key = $Action.key
    if ($Action.hive -eq 'SYSTEM') { $key = $key -replace '^ControlSet001(?=\\|$)', 'CurrentControlSet' }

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
            $parsedValue = ConvertTo-OnlineRegistryValue -ValueType $Action.valueType -Value ([string]$Action.value)

            if ($isNtUser) {
                ,([pscustomobject]@{
                    Kind = 'Set-RegistryValueForAllUsers'
                    Args = [ordered]@{ RelativeKeyPath = $Action.key; Name = $Action.name; Type = $type; Value = $parsedValue }
                    Description = "Set HKU:*\$($Action.key)!$($Action.name) = $($Action.value) (per-user, all loaded SIDs + tiny11_default hive when mounted)"
                })
            } else {
                ,([pscustomobject]@{
                    Kind = 'Set-RegistryValue'
                    Args = [ordered]@{ KeyPath = "$hivePrefix\$key"; Name = $Action.name; Type = $type; Value = $parsedValue }
                    Description = "Set $hivePrefix\$key!$($Action.name) = $($Action.value)"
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
                    Args = [ordered]@{ KeyPath = "$hivePrefix\$key" }
                    Description = "Remove $hivePrefix\$key"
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
