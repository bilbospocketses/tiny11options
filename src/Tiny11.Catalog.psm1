Set-StrictMode -Version Latest

$ValidActionTypes = @('provisioned-appx','filesystem','registry','registry-pattern-zero','scheduled-task')
$ValidHives       = @('COMPONENTS','DEFAULT','NTUSER','SOFTWARE','SYSTEM')

# What each action type must carry, and the words it may use. A mistake is reported when the
# catalog is loaded; the action handlers would meet it in the middle of a build.
$RequiredActionFields = @{
    'provisioned-appx'      = @('packagePrefix')
    'filesystem'            = @('op', 'path', 'recurse')
    'registry'              = @('op', 'hive', 'key')
    'registry-pattern-zero' = @('namePattern', 'valueType', 'key', 'hive')
    'scheduled-task'        = @('op', 'path', 'recurse')
}
$ValidActionOps = @{
    'filesystem'     = @('remove', 'takeown-and-remove')
    'registry'       = @('set', 'remove')
    'scheduled-task' = @('remove')
}
$ValidValueTypes = @{
    'registry'              = @('REG_DWORD', 'REG_QWORD', 'REG_SZ', 'REG_EXPAND_SZ', 'REG_BINARY', 'REG_MULTI_SZ')
    'registry-pattern-zero' = @('REG_DWORD', 'REG_QWORD')
}

function Assert-CatalogAction {
    param([Parameter(Mandatory)][string]$ItemId, [Parameter(Mandatory)] $Action)
    $names = @($Action.PSObject.Properties | ForEach-Object { $_.Name })
    $type = if ('type' -in $names) { $Action.type } else { '(none)' }
    if ($type -notin $ValidActionTypes) {
        throw "Catalog item '$ItemId' has invalid action type: $type (expected one of $($ValidActionTypes -join ', '))"
    }
    $required = @($RequiredActionFields[$type])
    if ($type -eq 'registry' -and 'op' -in $names -and $Action.op -eq 'set') { $required += @('name', 'valueType', 'value') }
    foreach ($field in $required) {
        if ($field -notin $names) { throw "Catalog item '$ItemId' $type action missing required field: $field" }
        # An empty path, key or prefix would reach the whole image. An empty value is a value.
        if ($field -notin 'value', 'recurse' -and [string]::IsNullOrWhiteSpace($Action.$field)) { throw "Catalog item '$ItemId' $type action has an empty field: $field" }
    }
    if ('hive' -in $names -and $Action.hive -notin $ValidHives) { throw "Catalog item '$ItemId' has invalid hive: $($Action.hive)" }
    if ($ValidActionOps.ContainsKey($type) -and $Action.op -notin $ValidActionOps[$type]) {
        throw "Catalog item '$ItemId' has invalid $type op: $($Action.op) (expected one of $($ValidActionOps[$type] -join ', '))"
    }
    if ('valueType' -in $required -and $Action.valueType -notin $ValidValueTypes[$type]) {
        throw "Catalog item '$ItemId' has invalid valueType: $($Action.valueType) (expected one of $($ValidValueTypes[$type] -join ', '))"
    }
}

function Get-Tiny11Catalog {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { throw "Catalog file not found: $Path" }

    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    try { $obj = $raw | ConvertFrom-Json } catch { throw "Catalog JSON parse error: $_" }

    if (-not $obj.PSObject.Properties.Name.Contains('version')) {
        throw "Catalog missing required field: version"
    }
    if ($obj.version -ne 1) { throw "Catalog version unsupported: $($obj.version) (expected 1)" }

    $categoryIds = @{}
    foreach ($cat in @($obj.categories)) {
        foreach ($field in 'id','displayName','description') {
            if (-not $cat.PSObject.Properties.Name.Contains($field)) {
                throw "Catalog category missing required field: $field"
            }
        }
        $categoryIds[$cat.id] = $true
    }

    $itemIds = @{}
    foreach ($item in @($obj.items)) {
        foreach ($field in 'id','category','displayName','description','default','runtimeDepsOn','actions') {
            if (-not $item.PSObject.Properties.Name.Contains($field)) {
                throw "Catalog item '$($item.id)' missing required field: $field"
            }
        }
        if (-not $categoryIds.ContainsKey($item.category)) {
            throw "Catalog item '$($item.id)' references unknown category: $($item.category)"
        }
        if ($item.default -notin 'apply','skip') {
            throw "Catalog item '$($item.id)' has invalid default: $($item.default) (expected 'apply' or 'skip')"
        }
        foreach ($action in @($item.actions)) { Assert-CatalogAction -ItemId $item.id -Action $action }
        if ($itemIds.ContainsKey($item.id)) { throw "Catalog item id is used twice: $($item.id)" }
        $itemIds[$item.id] = $true
    }

    foreach ($item in @($obj.items)) {
        foreach ($dep in @($item.runtimeDepsOn)) {
            if (-not $itemIds.ContainsKey($dep)) {
                throw "Catalog item '$($item.id)' has unknown runtimeDepsOn target: $dep"
            }
        }
    }

    [pscustomobject]@{
        Version    = $obj.version
        Categories = @($obj.categories)
        Items      = @($obj.items)
        Path       = (Resolve-Path -LiteralPath $Path).Path
    }
}

Export-ModuleMember -Function Get-Tiny11Catalog
