# tiny11 Core build mode — data accessors + operation orchestrators.
# Backs tiny11Coremaker-from-config.ps1 (the launcher's Core build wrapper).
#
# Reuses these existing modules where operations overlap with the standard
# tiny11 build: Tiny11.Iso (mount/dismount), Tiny11.Hives (load/unload),
# Tiny11.Wim (work folders, integrity), Tiny11.Worker (oscdimg),
# Tiny11.Actions.{Registry,Filesystem,ProvisionedAppx,ScheduledTask}.
# Core-unique operations (WinSxS wipe, /Remove-Package loop, .NET 3.5
# enable, Compress:max + Compress:recovery export sequence) live here.
#
# Spec: docs/superpowers/specs/2026-05-09-tiny11-core-mode-design.md

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Tiny11.PostBoot.psm1') -Force -Global -DisableNameChecking

# OS-intrinsic servicing tools resolved by absolute System32 path, not PATH (Local-
# Dependencies-Only). reg.exe/dism.exe can't be vendored -- they must be the host's to
# service the offline image; absolute paths also block PATH-hijacked stand-ins.
# Start-CoreProcess (dism/takeown/icacls) and Tiny11.Hives (reg) resolve them that way.

# ---------- Build log infrastructure ----------
# Persistent on-disk log of every Core build, written to $ScratchDir\tiny11-core-build.log.
# Survives the post-failure cleanup commands (those only nuke `mount/` and `source/` subdirs of the scratch root).
# What is in it: EXEC / EXIT / OUTPUT lines for every DISM, takeown and icacls call of this module
# (Start-CoreProcess), the phase boundaries (the wrapped ProgressCallback), the warnings
# (Write-CoreWarning), and the wrapper script's own params + any caught exception. reg.exe and
# oscdimg leave a line only when they fail: that ends the build, and the exception carries the
# command, its exit code and its output.

$script:Tiny11CoreLogPath = $null

function Set-Tiny11CoreLogPath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $script:Tiny11CoreLogPath = $Path
    # Truncate any prior log so each run starts clean (swallow if dir is gone or unwritable).
    try { Set-Content -LiteralPath $Path -Value '' -Encoding UTF8 -ErrorAction Stop } catch { }
}

function Write-CoreLog {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)
    if (-not $script:Tiny11CoreLogPath) { return }
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Message
    try { Add-Content -LiteralPath $script:Tiny11CoreLogPath -Value $line -Encoding UTF8 -ErrorAction Stop } catch { }
}

function Write-CoreWarning {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)
    # For what the user should know although the build goes on: the build log, and the warning
    # stream, which the wrapper script turns into a progress marker for the launcher.
    Write-CoreLog "WARNING: $Message"
    Write-Warning $Message
}

# Hardcoded provisioned-appx package prefixes that Core removes from every
# build. List ported verbatim from upstream tiny11Coremaker.ps1 line 119.
# Each entry is the package name with the "_" that separates it from the version, and
# a package goes when its full name begins with that. Without the "_", a longer name
# would go too.
function Get-Tiny11CoreAppxPrefixes {
    @(
        'Clipchamp.Clipchamp_'
        'Microsoft.BingNews_'
        'Microsoft.BingWeather_'
        'Microsoft.GamingApp_'
        'Microsoft.GetHelp_'
        'Microsoft.Getstarted_'
        'Microsoft.MicrosoftOfficeHub_'
        'Microsoft.MicrosoftSolitaireCollection_'
        'Microsoft.People_'
        'Microsoft.PowerAutomateDesktop_'
        'Microsoft.Todos_'
        'Microsoft.WindowsAlarms_'
        'microsoft.windowscommunicationsapps_'
        'Microsoft.WindowsFeedbackHub_'
        'Microsoft.WindowsMaps_'
        'Microsoft.WindowsSoundRecorder_'
        'Microsoft.Xbox.TCUI_'
        'Microsoft.XboxGamingOverlay_'
        'Microsoft.XboxGameOverlay_'
        'Microsoft.XboxSpeechToTextOverlay_'
        'Microsoft.YourPhone_'
        'Microsoft.ZuneMusic_'
        'Microsoft.ZuneVideo_'
        'MicrosoftCorporationII.MicrosoftFamily_'
        'MicrosoftCorporationII.QuickAssist_'
        'MicrosoftTeams_'
        'Microsoft.549981C3F5F10_'
        'Microsoft.Windows.Copilot_'
        'MSTeams_'
        'Microsoft.OutlookForWindows_'
        'Microsoft.Windows.Teams_'
        'Microsoft.Copilot_'
    )
}

# Extract the BCP-47 locale tag from `dism /Get-Intl` output.
#
# The "Default system UI language" line ships the image's primary UI locale as a
# BCP-47 tag. Most Windows 11 Language Packs use the 5-char xx-XX form (en-US,
# de-DE, ja-JP, zh-CN, zh-TW, ...) but Serbian Latin ships as `sr-Latn-RS` (and
# the deprecated-but-still-seen-in-older-images `sr-Latn-CS`). The regex below
# is general enough to also cover hypothetical longer tags (`ca-ES-valencia`,
# `chr-CHER-US`, `fil-PH`, `es-419`) so a future Windows release that promotes
# a LIP to a primary Language Pack doesn't silently fall back to en-US.
#
# Pre-L1 (v1.0.2 and earlier) the regex was `([a-zA-Z]{2}-[a-zA-Z]{2})` -- it
# matched only 5-char xx-XX codes and silently fell through to en-US for
# Serbian Latin, dropping the LanguageFeatures-*-sr-Latn-RS-Package removals.
# That's the gap this helper closes.
#
# Returns the captured tag (e.g. 'sr-Latn-RS') or 'en-US' as the safe default
# when the marker is absent / malformed (matches the prior fallback behaviour).
function Get-Tiny11CoreLanguageCodeFromDismIntl {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$DismIntlOutput)
    # BCP-47-ish: language (2-3 letters) + optional subtag chain (-XX or -XXXX etc.)
    # of 2-8 alphanumerics each. Covers script subtag (Latn, Cyrl, Arab, CHER),
    # region (US, RS, 419), and variant (valencia) forms.
    if ($DismIntlOutput -match 'Default system UI language\s*:\s*([a-zA-Z]{2,3}(?:-[a-zA-Z0-9]{2,8})*)') {
        return $Matches[1]
    }
    return 'en-US'
}

# DISM /Remove-Package patterns for Core's aggressive system-package removal.
# 12 entries; 4 are language-code-templated (LanguageFeatures-* family).
# Ported from upstream tiny11Coremaker.ps1 lines 135-149.
function Get-Tiny11CoreSystemPackagePatterns {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LanguageCode
    )
    @(
        'Microsoft-Windows-InternetExplorer-Optional-Package~31bf3856ad364e35'
        'Microsoft-Windows-Kernel-LA57-FoD-Package~31bf3856ad364e35~amd64'
        "Microsoft-Windows-LanguageFeatures-Handwriting-$LanguageCode-Package~31bf3856ad364e35"
        "Microsoft-Windows-LanguageFeatures-OCR-$LanguageCode-Package~31bf3856ad364e35"
        "Microsoft-Windows-LanguageFeatures-Speech-$LanguageCode-Package~31bf3856ad364e35"
        "Microsoft-Windows-LanguageFeatures-TextToSpeech-$LanguageCode-Package~31bf3856ad364e35"
        'Microsoft-Windows-MediaPlayer-Package~31bf3856ad364e35'
        'Microsoft-Windows-Wallpaper-Content-Extended-FoD-Package~31bf3856ad364e35'
        'Windows-Defender-Client-Package~31bf3856ad364e35~'
        'Microsoft-Windows-WordPad-FoD-Package~'
        'Microsoft-Windows-TabletPCMath-Package~'
        'Microsoft-Windows-StepsRecorder-Package~'
    )
}

# Filesystem paths Core deletes (relative to mounted scratchdir root).
# Each entry has RelPath (relative path from scratchdir) and Recurse
# (whether to recurse into directories — false for single-file targets).
# Ported from upstream tiny11Coremaker.ps1 lines 183-220.
# WinSxS architecture-specific WebView dir is handled separately by
# Invoke-Tiny11CoreWinSxsWipe (it's part of the WinSxS phase).
# WinRE.wim replacement is handled separately (delete+recreate empty file).
function Get-Tiny11CoreFilesystemTargets {
    @(
        [pscustomobject]@{ RelPath = 'Program Files (x86)\Microsoft\Edge';        Recurse = $true  }
        [pscustomobject]@{ RelPath = 'Program Files (x86)\Microsoft\EdgeUpdate';  Recurse = $true  }
        [pscustomobject]@{ RelPath = 'Program Files (x86)\Microsoft\EdgeCore';    Recurse = $true  }
        [pscustomobject]@{ RelPath = 'Windows\System32\OneDriveSetup.exe';        Recurse = $false }
        [pscustomobject]@{ RelPath = 'Windows\System32\Microsoft-Edge-Webview';   Recurse = $true  }
    )
}

# Scheduled-task XML files Core deletes from the mounted image.
# Paths relative to <scratchdir>\Windows\System32\Tasks\.
# Each entry has RelPath (relative task XML path) and Recurse
# (whether to recurse — true only for CEIP which is a folder containing multiple tasks).
# Ported from upstream tiny11Coremaker.ps1 lines 422-438.
function Get-Tiny11CoreScheduledTaskTargets {
    @(
        [pscustomobject]@{ RelPath = 'Microsoft\Windows\Application Experience\Microsoft Compatibility Appraiser'; Recurse = $false }
        [pscustomobject]@{ RelPath = 'Microsoft\Windows\Customer Experience Improvement Program';                    Recurse = $true  }
        [pscustomobject]@{ RelPath = 'Microsoft\Windows\Application Experience\ProgramDataUpdater';                  Recurse = $false }
        [pscustomobject]@{ RelPath = 'Microsoft\Windows\Chkdsk\Proxy';                                                Recurse = $false }
        [pscustomobject]@{ RelPath = 'Microsoft\Windows\Windows Error Reporting\QueueReporting';                     Recurse = $false }
        # WUB-recipe additions (2026-05-10): kill the scheduled tasks that re-enable WU services
        # on cadence. Without these, UpdateOrchestrator's Schedule Maintenance Work / Wake To Work /
        # Schedule Work re-enable wuauserv periodically, defeating Start=4 in the offline image.
        # WaaSMedic\PerformRemediation actively repairs disabled WU. Reference: Wub.ini
        # [TaskScheduler_List] section.
        [pscustomobject]@{ RelPath = 'Microsoft\Windows\WindowsUpdate';      Recurse = $true  }
        [pscustomobject]@{ RelPath = 'Microsoft\Windows\UpdateOrchestrator'; Recurse = $true  }
        [pscustomobject]@{ RelPath = 'Microsoft\Windows\WaaSMedic';          Recurse = $true  }
    )
}

# WinSxS subdirs preserved during Core's destructive WinSxS wipe.
# Per architecture: amd64 (31 entries) or arm64 (33 entries).
# Patterns are Get-ChildItem -Filter wildcards — most end in `_*` to match
# version-suffixed dirs. Non-wildcarded entries (Catalogs, Manifests, etc.)
# are exact directory names that exist verbatim under WinSxS.
# Ported from upstream tiny11Coremaker.ps1 lines 235-316.
# Note: upstream amd64 list has a duplicate entry; we de-dupe via Select-Object -Unique.
# Note: upstream arm64 array uses non-comma syntax in places; we normalize.
# Note: ValidateSet enforces architecture at parameter binding; the explicit
#   throw at the bottom is unreachable for valid invocations but kept as a
#   defensive guard if ValidateSet is ever loosened or the function is called
#   from contexts that bypass parameter validation.
function Get-Tiny11CoreWinSxsKeepList {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('amd64', 'arm64')]
        [string]$Architecture
    )

    if ($Architecture -eq 'amd64') {
        $list = @(
            'x86_microsoft.windows.common-controls_6595b64144ccf1df_*',
            'x86_microsoft.windows.gdiplus_6595b64144ccf1df_*',
            'x86_microsoft.windows.i..utomation.proxystub_6595b64144ccf1df_*',
            'x86_microsoft.windows.isolationautomation_6595b64144ccf1df_*',
            'x86_microsoft-windows-s..ngstack-onecorebase_31bf3856ad364e35_*',
            'x86_microsoft-windows-s..stack-termsrv-extra_31bf3856ad364e35_*',
            'x86_microsoft-windows-servicingstack_31bf3856ad364e35_*',
            'x86_microsoft-windows-servicingstack-inetsrv_*',
            'x86_microsoft-windows-servicingstack-onecore_*',
            'amd64_microsoft.vc80.crt_1fc8b3b9a1e18e3b_*',
            'amd64_microsoft.vc90.crt_1fc8b3b9a1e18e3b_*',
            'amd64_microsoft.windows.c..-controls.resources_6595b64144ccf1df_*',
            'amd64_microsoft.windows.common-controls_6595b64144ccf1df_*',
            'amd64_microsoft.windows.gdiplus_6595b64144ccf1df_*',
            'amd64_microsoft.windows.i..utomation.proxystub_6595b64144ccf1df_*',
            'amd64_microsoft.windows.isolationautomation_6595b64144ccf1df_*',
            'amd64_microsoft-windows-s..stack-inetsrv-extra_31bf3856ad364e35_*',
            'amd64_microsoft-windows-s..stack-msg.resources_31bf3856ad364e35_*',
            'amd64_microsoft-windows-s..stack-termsrv-extra_31bf3856ad364e35_*',
            'amd64_microsoft-windows-servicingstack_31bf3856ad364e35_*',
            'amd64_microsoft-windows-servicingstack-inetsrv_31bf3856ad364e35_*',
            'amd64_microsoft-windows-servicingstack-msg_31bf3856ad364e35_*',
            'amd64_microsoft-windows-servicingstack-onecore_31bf3856ad364e35_*',
            'Catalogs',
            'FileMaps',
            'Fusion',
            'InstallTemp',
            'Manifests',
            'x86_microsoft.vc80.crt_1fc8b3b9a1e18e3b_*',
            'x86_microsoft.vc90.crt_1fc8b3b9a1e18e3b_*',
            'x86_microsoft.windows.c..-controls.resources_6595b64144ccf1df_*'
        )
        # de-dupe (upstream listed x86_microsoft.windows.c..-controls.resources twice at lines 267-268)
        return $list | Select-Object -Unique
    }

    if ($Architecture -eq 'arm64') {
        return @(
            'arm64_microsoft-windows-servicingstack-onecore_31bf3856ad364e35_*',
            'Catalogs',
            'FileMaps',
            'Fusion',
            'InstallTemp',
            'Manifests',
            'SettingsManifests',
            'Temp',
            'x86_microsoft.vc80.crt_1fc8b3b9a1e18e3b_*',
            'x86_microsoft.vc90.crt_1fc8b3b9a1e18e3b_*',
            'x86_microsoft.windows.c..-controls.resources_6595b64144ccf1df_*',
            'x86_microsoft.windows.common-controls_6595b64144ccf1df_*',
            'x86_microsoft.windows.gdiplus_6595b64144ccf1df_*',
            'x86_microsoft.windows.i..utomation.proxystub_6595b64144ccf1df_*',
            'x86_microsoft.windows.isolationautomation_6595b64144ccf1df_*',
            'arm_microsoft.windows.c..-controls.resources_6595b64144ccf1df_*',
            'arm_microsoft.windows.common-controls_6595b64144ccf1df_*',
            'arm_microsoft.windows.gdiplus_6595b64144ccf1df_*',
            'arm_microsoft.windows.i..utomation.proxystub_6595b64144ccf1df_*',
            'arm_microsoft.windows.isolationautomation_6595b64144ccf1df_*',
            'arm64_microsoft.vc80.crt_1fc8b3b9a1e18e3b_*',
            'arm64_microsoft.vc90.crt_1fc8b3b9a1e18e3b_*',
            'arm64_microsoft.windows.c..-controls.resources_6595b64144ccf1df_*',
            'arm64_microsoft.windows.common-controls_6595b64144ccf1df_*',
            'arm64_microsoft.windows.gdiplus_6595b64144ccf1df_*',
            'arm64_microsoft.windows.i..utomation.proxystub_6595b64144ccf1df_*',
            'arm64_microsoft.windows.isolationautomation_6595b64144ccf1df_*',
            'arm64_microsoft-windows-servicing-adm_31bf3856ad364e35_*',
            'arm64_microsoft-windows-servicingcommon_31bf3856ad364e35_*',
            'arm64_microsoft-windows-servicing-onecore-uapi_31bf3856ad364e35_*',
            'arm64_microsoft-windows-servicingstack_31bf3856ad364e35_*',
            'arm64_microsoft-windows-servicingstack-inetsrv_31bf3856ad364e35_*',
            'arm64_microsoft-windows-servicingstack-msg_31bf3856ad364e35_*'
        )
    }

    throw "Unknown architecture: $Architecture. Expected 'amd64' or 'arm64'."
}

# Registry operations applied to the offline-mounted hives during a Core
# build. 100 entries across 7 categories matching the build pipeline phases:
# bypass-sysreqs (10), sponsored-apps (26), telemetry (10),
# defender-disable (6), update-disable (18), ifeo-block (13), misc (17).
# Three ContentDeliveryManager values are listed twice, as upstream does.
#
# Schema: each entry is a PSCustomObject with these fields:
#   Category : phase-tag for filtering (one of the 7 known values)
#   Op       : 'add' (REG ADD) or 'delete' (REG DELETE)
#   Hive     : hive prefix used in offline mount (e.g. 'zSOFTWARE')
#   Path     : registry path under the hive (no leading backslash)
#   Name     : value name (add ops and some delete-value ops)
#   Type     : REG_DWORD / REG_SZ etc. (add ops only)
#   Value    : the value to set (add ops only)
#
# Consumed by the registry-* phases in Invoke-Tiny11CoreBuildPipeline,
# which filters by Category and writes each entry with Set-CoreRegistryTweak.
#
# Ported from upstream tiny11Coremaker.ps1 lines 340-470 (install.wim hive
# edits). Upstream has 81 '& reg' invocations plus 2 bare 'reg delete' calls
# for Edge (lines 392-393) and 5 Set-ItemProperty calls for Defender services
# (lines 467-469) — all captured here. Upstream duplicates de-duplicated:
#   - ContentDeliveryAllowed appears 3x (lines 356/358/359) -> 1 entry
#   - SubscribedContentEnabled appears 2x (lines 366/373) -> 1 entry
#
# The boot.wim bypass-sysreqs subset (upstream lines 503-514) is applied
# separately by Plan Task 12's boot-wim phase, which re-uses the
# bypass-sysreqs category from THIS data plus one extra Setup\CmdLine entry
# inlined there.
function Get-Tiny11CoreRegistryTweaks {
    @(
        # bypass-sysreqs (10 entries) — install.wim
        # Upstream lines 341-350: UnsupportedHardwareNotificationCache + LabConfig + MoSetup
        [pscustomobject]@{ Category='bypass-sysreqs'; Op='add'; Hive='zDEFAULT'; Path='Control Panel\UnsupportedHardwareNotificationCache'; Name='SV1'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='bypass-sysreqs'; Op='add'; Hive='zDEFAULT'; Path='Control Panel\UnsupportedHardwareNotificationCache'; Name='SV2'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='bypass-sysreqs'; Op='add'; Hive='zNTUSER';  Path='Control Panel\UnsupportedHardwareNotificationCache'; Name='SV1'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='bypass-sysreqs'; Op='add'; Hive='zNTUSER';  Path='Control Panel\UnsupportedHardwareNotificationCache'; Name='SV2'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='bypass-sysreqs'; Op='add'; Hive='zSYSTEM';  Path='Setup\LabConfig'; Name='BypassCPUCheck'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='bypass-sysreqs'; Op='add'; Hive='zSYSTEM';  Path='Setup\LabConfig'; Name='BypassRAMCheck'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='bypass-sysreqs'; Op='add'; Hive='zSYSTEM';  Path='Setup\LabConfig'; Name='BypassSecureBootCheck'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='bypass-sysreqs'; Op='add'; Hive='zSYSTEM';  Path='Setup\LabConfig'; Name='BypassStorageCheck'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='bypass-sysreqs'; Op='add'; Hive='zSYSTEM';  Path='Setup\LabConfig'; Name='BypassTPMCheck'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='bypass-sysreqs'; Op='add'; Hive='zSYSTEM';  Path='Setup\MoSetup'; Name='AllowUpgradesWithUnsupportedTPMOrCPU'; Type='REG_DWORD'; Value=1 }

        # sponsored-apps (26 entries) — ContentDeliveryManager + CloudContent + PolicyManager +
        # PushToInstall + MRT + Subscription deletes. De-duped from upstream (ContentDeliveryAllowed
        # appeared 3x at lines 356/358/359; SubscribedContentEnabled appeared 2x at lines 366/373).
        # Upstream lines 352-380.
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='OemPreInstalledAppsEnabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='PreInstalledAppsEnabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='SilentInstalledAppsEnabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\CloudContent'; Name='DisableWindowsConsumerFeatures'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='ContentDeliveryAllowed'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\PolicyManager\current\device\Start'; Name='ConfigureStartPins'; Type='REG_SZ'; Value='{"pinnedList": [{}]}' }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='FeatureManagementEnabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='OemPreInstalledAppsEnabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='PreInstalledAppsEnabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='PreInstalledAppsEverEnabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='SilentInstalledAppsEnabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='SoftLandingEnabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='SubscribedContentEnabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='SubscribedContent-310093Enabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='SubscribedContent-338388Enabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='SubscribedContent-338389Enabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='SubscribedContent-338393Enabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='SubscribedContent-353694Enabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='SubscribedContent-353696Enabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='SystemPaneSuggestionsEnabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\PushToInstall'; Name='DisablePushToInstall'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\MRT'; Name='DontOfferThroughWUAU'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='delete'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager\Subscriptions' }
        [pscustomobject]@{ Category='sponsored-apps'; Op='delete'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager\SuggestedApps' }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\CloudContent'; Name='DisableConsumerAccountStateContent'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='sponsored-apps'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\CloudContent'; Name='DisableCloudOptimizedContent'; Type='REG_DWORD'; Value=1 }

        # misc (17 entries) — BypassNRO, Reserved Storage, BitLocker, Chat icon, TaskbarMn,
        # Edge uninstall reg deletes, OneDrive backup, DevHome/Outlook prevent+delete,
        # Copilot, Edge HubsSidebar, Explorer SearchBoxSuggestions, Teams, Mail.
        # Upstream lines 382, 385, 387, 389-390, 392-393, 395, 408-415, 417, 419.
        # Note: lines 392-393 use bare 'reg delete' (not '& reg') in upstream.
        [pscustomobject]@{ Category='misc'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows\CurrentVersion\OOBE'; Name='BypassNRO'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='misc'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows\CurrentVersion\ReserveManager'; Name='ShippedWithReserves'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='misc'; Op='add'; Hive='zSYSTEM';   Path='ControlSet001\Control\BitLocker'; Name='PreventDeviceEncryption'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='misc'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\Windows Chat'; Name='ChatIcon'; Type='REG_DWORD'; Value=3 }
        [pscustomobject]@{ Category='misc'; Op='add'; Hive='zNTUSER';   Path='SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced'; Name='TaskbarMn'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='misc'; Op='delete'; Hive='zSOFTWARE'; Path='WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge' }
        [pscustomobject]@{ Category='misc'; Op='delete'; Hive='zSOFTWARE'; Path='WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge Update' }
        [pscustomobject]@{ Category='misc'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\OneDrive'; Name='DisableFileSyncNGSC'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='misc'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows\CurrentVersion\WindowsUpdate\Orchestrator\UScheduler\OutlookUpdate'; Name='workCompleted'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='misc'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows\CurrentVersion\WindowsUpdate\Orchestrator\UScheduler\DevHomeUpdate'; Name='workCompleted'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='misc'; Op='delete'; Hive='zSOFTWARE'; Path='Microsoft\WindowsUpdate\Orchestrator\UScheduler_Oobe\OutlookUpdate' }
        [pscustomobject]@{ Category='misc'; Op='delete'; Hive='zSOFTWARE'; Path='Microsoft\WindowsUpdate\Orchestrator\UScheduler_Oobe\DevHomeUpdate' }
        [pscustomobject]@{ Category='misc'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\WindowsCopilot'; Name='TurnOffWindowsCopilot'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='misc'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Edge'; Name='HubsSidebarEnabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='misc'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\Explorer'; Name='DisableSearchBoxSuggestions'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='misc'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Teams'; Name='DisableInstallation'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='misc'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\Windows Mail'; Name='PreventRun'; Type='REG_DWORD'; Value=1 }

        # telemetry (10 entries) — AdvertisingInfo, Privacy, OnlineSpeechPrivacy, Input TIPC,
        # InputPersonalization, TrainedDataStore, Personalization, DataCollection, dmwappushservice.
        # Upstream lines 397-406.
        [pscustomobject]@{ Category='telemetry'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo'; Name='Enabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='telemetry'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Windows\CurrentVersion\Privacy'; Name='TailoredExperiencesWithDiagnosticDataEnabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='telemetry'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Speech_OneCore\Settings\OnlineSpeechPrivacy'; Name='HasAccepted'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='telemetry'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Input\TIPC'; Name='Enabled'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='telemetry'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\InputPersonalization'; Name='RestrictImplicitInkCollection'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='telemetry'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\InputPersonalization'; Name='RestrictImplicitTextCollection'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='telemetry'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\InputPersonalization\TrainedDataStore'; Name='HarvestContacts'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='telemetry'; Op='add'; Hive='zNTUSER';  Path='Software\Microsoft\Personalization\Settings'; Name='AcceptedPrivacyPolicy'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='telemetry'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\DataCollection'; Name='AllowTelemetry'; Type='REG_DWORD'; Value=0 }
        [pscustomobject]@{ Category='telemetry'; Op='add'; Hive='zSYSTEM';  Path='ControlSet001\Services\dmwappushservice'; Name='Start'; Type='REG_DWORD'; Value=4 }

        # update-disable (18 entries)— RunOnce post-OOBE WU stops, WindowsUpdate policies,
        # wuauserv Start=4, WaaSMedicSVC/UsoSvc service deletions, NoAutoUpdate, DisableOnline.
        # Upstream lines 441-456.
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows\CurrentVersion\RunOnce'; Name='StopWUPostOOBE1'; Type='REG_SZ'; Value='net stop wuauserv' }
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows\CurrentVersion\RunOnce'; Name='StopWUPostOOBE2'; Type='REG_SZ'; Value='sc stop wuauserv' }
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows\CurrentVersion\RunOnce'; Name='StopWUPostOOBE3'; Type='REG_SZ'; Value='sc config wuauserv start= disabled' }
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows\CurrentVersion\RunOnce'; Name='DisbaleWUPostOOBE1'; Type='REG_SZ'; Value='reg add HKLM\SYSTEM\CurrentControlSet\Services\wuauserv /v Start /t REG_DWORD /d 4 /f' }
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows\CurrentVersion\RunOnce'; Name='DisbaleWUPostOOBE2'; Type='REG_SZ'; Value='reg add HKLM\SYSTEM\ControlSet001\Services\wuauserv /v Start /t REG_DWORD /d 4 /f' }
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\WindowsUpdate'; Name='DoNotConnectToWindowsUpdateInternetLocations'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\WindowsUpdate'; Name='DisableWindowsUpdateAccess'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\WindowsUpdate'; Name='WUServer'; Type='REG_SZ'; Value='localhost' }
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\WindowsUpdate'; Name='WUStatusServer'; Type='REG_SZ'; Value='localhost' }
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\WindowsUpdate'; Name='UpdateServiceUrlAlternate'; Type='REG_SZ'; Value='localhost' }
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\WindowsUpdate\AU'; Name='UseWUServer'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows\CurrentVersion\OOBE'; Name='DisableOnline'; Type='REG_DWORD'; Value=1 }
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSYSTEM';  Path='ControlSet001\Services\wuauserv'; Name='Start'; Type='REG_DWORD'; Value=4 }
        [pscustomobject]@{ Category='update-disable'; Op='delete'; Hive='zSYSTEM';  Path='ControlSet001\Services\WaaSMedicSVC' }
        [pscustomobject]@{ Category='update-disable'; Op='delete'; Hive='zSYSTEM';  Path='ControlSet001\Services\UsoSvc' }
        # WUB-recipe additions (2026-05-10): dosvc (Delivery Optimization) and InstallService.
        # Both can re-enable wuauserv on trigger events. WUB sets dosvc=4 and InstallService=4
        # by default. Reference: Wub.ini [Service_List] section.
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSYSTEM';  Path='ControlSet001\Services\dosvc';          Name='Start'; Type='REG_DWORD'; Value=4 }
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSYSTEM';  Path='ControlSet001\Services\InstallService'; Name='Start'; Type='REG_DWORD'; Value=4 }
        [pscustomobject]@{ Category='update-disable'; Op='add'; Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\WindowsUpdate\AU'; Name='NoAutoUpdate'; Type='REG_DWORD'; Value=1 }

        # defender-disable (6 entries) — 5 services Start=4 (via Set-ItemProperty in upstream
        # lines 459-469) + SettingsPageVisibility (upstream line 470).
        # 2026-05-12: upstream's `hide:virus` token doesn't exist in the ms-settings:
        # URI scheme on Win11 25H2 (and likely never did since virus-protection lives
        # in the Windows Security app, not Settings). Replaced with `windowsdefender`,
        # which IS documented (learn.microsoft.com/en-us/windows/uwp/launch-resume/
        # launch-settings-app, "Update and security" section: Windows Security |
        # ms-settings:windowsdefender). Since tiny11Core removes Defender entirely,
        # hiding the whole Windows Security entry in Settings is functionally cleaner
        # than the upstream's surgical-but-broken intent of hiding only the virus
        # sub-page. Pester guard in `tests/Tiny11.Core.Tests.ps1` locks the token.
        [pscustomobject]@{ Category='defender-disable'; Op='add'; Hive='zSYSTEM'; Path='ControlSet001\Services\WinDefend'; Name='Start'; Type='REG_DWORD'; Value=4 }
        [pscustomobject]@{ Category='defender-disable'; Op='add'; Hive='zSYSTEM'; Path='ControlSet001\Services\WdNisSvc'; Name='Start'; Type='REG_DWORD'; Value=4 }
        [pscustomobject]@{ Category='defender-disable'; Op='add'; Hive='zSYSTEM'; Path='ControlSet001\Services\WdNisDrv'; Name='Start'; Type='REG_DWORD'; Value=4 }
        [pscustomobject]@{ Category='defender-disable'; Op='add'; Hive='zSYSTEM'; Path='ControlSet001\Services\WdFilter'; Name='Start'; Type='REG_DWORD'; Value=4 }
        [pscustomobject]@{ Category='defender-disable'; Op='add'; Hive='zSYSTEM'; Path='ControlSet001\Services\Sense'; Name='Start'; Type='REG_DWORD'; Value=4 }
        [pscustomobject]@{ Category='defender-disable'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows\CurrentVersion\Policies\Explorer'; Name='SettingsPageVisibility'; Type='REG_SZ'; Value='hide:windowsdefender;windowsupdate' }

        # ifeo-block (13 entries) — WUB-recipe IFEO Debugger redirects (2026-05-10).
        # For each blocked exe, set HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\<exe>\Debugger
        # to "systray.exe". When Windows tries to launch the blocked exe it invokes systray.exe as the
        # "debugger" first; systray is a benign no-op stub, so the original exe never runs. This stops
        # the WaaSMedic / UsoClient / Update-Assistant runtime repair mechanisms that re-enable WU services.
        # Reference: Wub.ini [Block_Process_List] section (entries with action 2 = Block).
        # Note: upfc.exe and dismHost.exe from WUB's list are NOT blocked (WUB sets them to action 0)
        # because they have legitimate uses outside the WU repair chain.
        [pscustomobject]@{ Category='ifeo-block'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows NT\CurrentVersion\Image File Execution Options\WaaSMedic.exe';           Name='Debugger'; Type='REG_SZ'; Value='systray.exe' }
        [pscustomobject]@{ Category='ifeo-block'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows NT\CurrentVersion\Image File Execution Options\WaasMedicAgent.exe';      Name='Debugger'; Type='REG_SZ'; Value='systray.exe' }
        [pscustomobject]@{ Category='ifeo-block'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows NT\CurrentVersion\Image File Execution Options\Windows10Upgrade.exe';    Name='Debugger'; Type='REG_SZ'; Value='systray.exe' }
        [pscustomobject]@{ Category='ifeo-block'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows NT\CurrentVersion\Image File Execution Options\Windows10UpgraderApp.exe';Name='Debugger'; Type='REG_SZ'; Value='systray.exe' }
        [pscustomobject]@{ Category='ifeo-block'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows NT\CurrentVersion\Image File Execution Options\UpdateAssistant.exe';     Name='Debugger'; Type='REG_SZ'; Value='systray.exe' }
        [pscustomobject]@{ Category='ifeo-block'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows NT\CurrentVersion\Image File Execution Options\UsoClient.exe';           Name='Debugger'; Type='REG_SZ'; Value='systray.exe' }
        [pscustomobject]@{ Category='ifeo-block'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows NT\CurrentVersion\Image File Execution Options\remsh.exe';               Name='Debugger'; Type='REG_SZ'; Value='systray.exe' }
        [pscustomobject]@{ Category='ifeo-block'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows NT\CurrentVersion\Image File Execution Options\EOSnotify.exe';           Name='Debugger'; Type='REG_SZ'; Value='systray.exe' }
        [pscustomobject]@{ Category='ifeo-block'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows NT\CurrentVersion\Image File Execution Options\SihClient.exe';           Name='Debugger'; Type='REG_SZ'; Value='systray.exe' }
        [pscustomobject]@{ Category='ifeo-block'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows NT\CurrentVersion\Image File Execution Options\InstallAgent.exe';        Name='Debugger'; Type='REG_SZ'; Value='systray.exe' }
        [pscustomobject]@{ Category='ifeo-block'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows NT\CurrentVersion\Image File Execution Options\MusNotification.exe';     Name='Debugger'; Type='REG_SZ'; Value='systray.exe' }
        [pscustomobject]@{ Category='ifeo-block'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows NT\CurrentVersion\Image File Execution Options\MusNotificationUx.exe';   Name='Debugger'; Type='REG_SZ'; Value='systray.exe' }
        [pscustomobject]@{ Category='ifeo-block'; Op='add'; Hive='zSOFTWARE'; Path='Microsoft\Windows NT\CurrentVersion\Image File Execution Options\MoNotificationUx.exe';    Name='Debugger'; Type='REG_SZ'; Value='systray.exe' }
    )
}

# Internal helper: invoke an external .exe with controlled args, capture
# exit code + output. Wrapped as a named function so Pester `Mock` can
# intercept cleanly during unit tests (the `&` call operator is harder
# to mock reliably). Not exported.
# Logs EXEC / EXIT / OUTPUT to the build log if Set-Tiny11CoreLogPath has been called.
function Start-CoreProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FileName,
        [string[]]$Arguments = @()
    )
    $argDisplay = ($Arguments | ForEach-Object { if ($_ -match '\s') { "`"$_`"" } else { $_ } }) -join ' '
    Write-CoreLog "EXEC: $FileName $argDisplay"
    # Localize EAP so native-exe stderr captured via 2>&1 doesn't auto-terminate when the
    # script-scope $ErrorActionPreference is 'Stop' (as it is in tiny11Coremaker-from-config.ps1).
    # Our callers handle non-zero $LASTEXITCODE explicitly via Invoke-CoreDism wrappers + visibility
    # upgrades (D4.3/D5.4/D21.3/D23.3); we don't want a stderr line alone to throw with bare DISM
    # text as the Exception.Message before the caller can compose a contextual error.
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    # v1.0.8 audit WARNING ps-modules A8: initialize $exit to a sentinel so
    # under StrictMode the post-try access never hits an unset variable. Wrap
    # the native invocation in an inner try/catch -- if & $FileName itself
    # throws (e.g. FileName doesn't exist), rethrow with context naming the
    # file so the caller sees a useful error instead of bare native text.
    $exit = -1
    $output = $null
    try {
        try {
            # Resolve a bare OS tool name (dism.exe/takeown.exe/icacls.exe) to its absolute
            # System32 path (Local-Dependencies-Only); a path-bearing FileName is used as-is.
            $resolved = if ($FileName -match '[\\/]') { $FileName } else { Join-Path $env:SystemRoot "System32\$FileName" }
            $output = & $resolved @Arguments 2>&1
            $exit = $LASTEXITCODE
        }
        catch {
            throw "Start-CoreProcess: invocation of '$FileName' failed before exit-code was captured: $($_.Exception.Message)"
        }
    } finally {
        $ErrorActionPreference = $prevEAP
    }
    $outStr = if ($null -ne $output) { $output -join "`n" } else { '' }
    Write-CoreLog "EXIT: $exit"
    if ($outStr.Trim()) { Write-CoreLog ("OUTPUT:`n" + $outStr) }
    [pscustomobject]@{
        ExitCode = $exit
        Output   = $outStr
    }
}

# Wrapper for dism.exe invocations (mounting, removing packages, exporting,
# cleanup, etc.). Returns @{ExitCode, Output}; callers check ExitCode and
# throw on non-zero with descriptive context.
function Invoke-CoreDism {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$Arguments
    )
    Start-CoreProcess -FileName 'dism.exe' -Arguments $Arguments
}

# Wrapper for takeown.exe — assigns Administrators ownership of $Path (/A; without
# it the owner would be the current user).
# /D <yes> answers the confirmation prompt for inaccessible directories.
function Invoke-CoreTakeown {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$Recurse
    )
    # /D <answer> is only valid when /R is also passed — takeown rejects
    # `/D Y` standalone with "ERROR: /D should be specified only with /R."
    # When /R IS passed, /D answers the per-directory inaccessible-listing
    # prompt without blocking on stdin (we run inside a non-interactive
    # subprocess so an unanswered prompt would hang). Upstream Coremaker
    # itself never uses /D — it runs interactively and the user can answer
    # the prompt manually if it fires; we can't, so we pre-answer, with the
    # letter of the Windows display language (Get-Tiny11TakeownYes).
    # -Recurse only after Remove-Tiny11FolderLink: a link in the image can point
    # to a folder of the build PC. /SKIPSL is the second line of defense.
    $argList = @('/F', $Path, '/A')
    if ($Recurse) { $argList += @('/R', '/SKIPSL', '/D', (Get-Tiny11TakeownYes)) }
    $result = Start-CoreProcess -FileName 'takeown.exe' -Arguments $argList
    if ($result.ExitCode -ne 0) { Write-CoreWarning "takeown on '$(Get-Tiny11RealPath -Text $Path)' failed (exit $($result.ExitCode)): $($result.Output -split "`n" | Select-Object -Last 1)" }
    $result
}

# Wrapper for icacls.exe — grants Administrators full control, by SID because the
# group's name is localized. /T recurses, /L works on a link itself and not on
# its target, /C continues on errors. -Recurse: same rule as Invoke-CoreTakeown.
function Invoke-CoreIcacls {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$Recurse
    )
    # Local var named $argList (not $args) -- $args is a PS automatic variable.
    # Under Set-StrictMode -Version Latest the assignment is fragile and
    # version-dependent; a misfire would call icacls without arguments and
    # leave subsequent Remove-Item access-denied. Matches Invoke-CoreTakeown
    # immediately above.
    $argList = @($Path, '/grant', '*S-1-5-32-544:F')
    if ($Recurse) { $argList += @('/T', '/L', '/C') }
    $result = Start-CoreProcess -FileName 'icacls.exe' -Arguments $argList
    if ($result.ExitCode -ne 0) { Write-CoreWarning "icacls on '$(Get-Tiny11RealPath -Text $Path)' failed (exit $($result.ExitCode)): $($result.Output -split "`n" | Select-Object -Last 1)" }
    $result
}

# Removes one file or folder from the mounted image. What cannot be removed is a
# warning, not an error, as upstream tolerates it. Links go first, and one that cannot
# be removed is an error: nothing recursive may run while it is there.
function Remove-CoreImageItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][bool]$Recurse,
        [Parameter(Mandatory)][bool]$TakeOwnership
    )
    $delete = {
        param($Item)
        # For a single file too: through a link, takeown and icacls would change a file of this PC.
        Remove-Tiny11FolderLink -Path $Item     # throws when a link could be left, and that ends the build
        if (-not (Test-Path -LiteralPath $Item)) { return }     # it was a link itself
        if ($TakeOwnership) {
            Invoke-CoreTakeown -Path $Item -Recurse:$Recurse | Out-Null
            Invoke-CoreIcacls  -Path $Item -Recurse:$Recurse | Out-Null
        }
        Remove-Item -LiteralPath $Item -Recurse:$Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($Recurse) { Use-Tiny11ShortPath -Path $Path -Script $delete } else { & $delete $Path }
    if (Test-Path -LiteralPath $Path) { Write-CoreWarning "'$Name' could not be removed from the image." }
}

# Ends a DISM mount, and never throws, because it runs in finally blocks. A
# commit that keeps failing is followed by a discard: the build is lost either
# way, but the PC must not be left with a live mount.
#   Saved    : the changes are in the image file
#   Released : DISM confirmed that the image is no longer mounted
#   Message  : what went wrong, if anything
function Dismount-CoreImage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$MountDir,
        [Parameter(Mandatory)][bool]$Save
    )
    $problems = @()
    foreach ($flag in $(if ($Save) { '/Commit', '/Discard' } else { '/Discard' })) {
        foreach ($wait in 0, 2, 4) {
            if ($wait) { Start-Sleep -Seconds $wait }
            $result = Invoke-CoreDism -Arguments @('/English', '/Unmount-Image', "/MountDir:$MountDir", $flag)
            if ($result.ExitCode -eq 0) { return [pscustomobject]@{ Saved = ($flag -eq '/Commit'); Released = $true; Message = ($problems -join ' ') } }
        }
        $problems += "DISM /Unmount-Image $flag failed (exit $($result.ExitCode)): $($result.Output)"
    }
    [pscustomobject]@{ Saved = $false; Released = $false; Message = ($problems -join ' ') }
}

# Writes one entry of Get-Tiny11CoreRegistryTweaks into the loaded offline hives.
# A refused write throws: an image that keeps Defender or Windows Update enabled
# must not be reported as built.
function Set-CoreRegistryTweak {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Tweak)
    $fullKey = "HKLM\$($Tweak.Hive)\$($Tweak.Path)"
    if ($Tweak.Op -eq 'add') {
        Invoke-RegCommand 'add' $fullKey '/v' $Tweak.Name '/t' $Tweak.Type '/d' (ConvertTo-Tiny11RegData -Value $Tweak.Value) '/f' | Out-Null
        return
    }
    # A delete of something absent is a no-op. Ask first: reg.exe's error text is localized.
    $target = @($fullKey)
    if ($Tweak.PSObject.Properties['Name'] -and $Tweak.Name) { $target += @('/v', $Tweak.Name) }
    if ((Invoke-Tiny11RegExe 'query' @target).ExitCode -eq 0) { Invoke-RegCommand 'delete' @target '/f' | Out-Null }
}

# DISM /Remove-Package loop. Enumerates installed packages once, then
# removes any whose identity matches one of the supplied patterns
# (prefix-matched). Non-fatal on zero matches per pattern (a pattern
# matching nothing means the source ISO didn't include that component).
# Fatal if DISM /Get-Packages itself errors.
function Invoke-Tiny11CoreSystemPackageRemoval {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ScratchDir,
        [Parameter(Mandatory)][string[]]$Patterns
    )

    # D5.1 — /English forces English DISM output for the -like pattern filter (deliberate addition over upstream's bare `& dism`).
    $enumResult = Invoke-CoreDism -Arguments @('/English', "/image:$ScratchDir", '/Get-Packages', '/Format:Table')
    if ($enumResult.ExitCode -ne 0) {
        throw "dism /Get-Packages failed (exit $($enumResult.ExitCode)): $($enumResult.Output)"
    }

    # Upstream approach (tiny11Coremaker.ps1 lines 153-161): split output on newlines,
    # then for each pattern filter lines where the full line matches the prefix.
    # The identity is extracted as the first whitespace-delimited token from each
    # matching line. Header and label lines are naturally excluded because they
    # don't match any package-identity prefix pattern.
    # D5.2 — Select-Object -Skip 1 matches upstream parity (skip the table header line).
    $allLines = $enumResult.Output -split "`n" | Select-Object -Skip 1

    foreach ($pattern in $Patterns) {
        $matchedItems = $allLines |
            Where-Object { $_ -like "$pattern*" } |
            ForEach-Object { ($_ -split '\s+')[0] }
        if (-not $matchedItems) {
            Write-Verbose "No matches for pattern: $pattern (non-fatal — package may be absent in this ISO version)"
            continue
        }
        foreach ($identity in $matchedItems) {
            $removeResult = Invoke-CoreDism -Arguments @('/English', "/image:$ScratchDir", '/Remove-Package', "/PackageName:$identity")
            if ($removeResult.ExitCode -ne 0) {
                # D5.4 — a warning, so the failure is visible; build still continues per upstream tolerance.
                Write-CoreWarning "dism /Remove-Package $identity failed (exit $($removeResult.ExitCode)) — non-fatal, continuing"
            }
        }
    }
}

# Enable .NET 3.5 in the offline image via DISM. Only invoked when the
# user checked the .NET 3.5 box in Step 1 (-EnableNet35:$true). Source
# path is the sources\sxs directory inside the copied ISO contents
# (typically <scratch>\source\sources\sxs). Throws if the sxs directory
# is missing — usually means the user's ISO doesn't bundle SxS payloads.
function Invoke-Tiny11CoreNet35Enable {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ScratchDir,
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][bool]$EnableNet35
    )

    if (-not $EnableNet35) {
        Write-Verbose '.NET 3.5 enable skipped (-EnableNet35:$false)'
        return
    }

    if (-not (Test-Path -LiteralPath $SourcePath)) {
        throw ".NET 3.5 source not found at $SourcePath. Verify your Windows 11 ISO includes sources\sxs. Either uncheck Enable .NET 3.5 in Step 1 and rebuild, or use a complete Win11 multi-edition ISO."
    }

    $result = Invoke-CoreDism -Arguments @(
        '/English',
        "/image:$ScratchDir",
        '/enable-feature',
        '/featurename:NetFX3',
        '/All',
        "/source:$SourcePath"
    )
    if ($result.ExitCode -ne 0) {
        throw "DISM /enable-feature NetFX3 failed (exit $($result.ExitCode)): $($result.Output)"
    }
}

# The copied source can have an answer file, above all when it is an ISO this app made in Standard
# mode. When that names an edition by a number other than 1, it cannot fit: a Core ISO has one
# edition, number 1. The file that this app wrote up to 1.0.31 goes too: it has no command for the
# first sign-in, and Windows Setup puts it in the place of Core's own Windows\Panther\unattend.xml.
# Every other answer file stays as it is, a user's own included.
# $SourceDir is the copy that becomes the ISO, never the source itself.
function Remove-UnfitAnswerFile {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SourceDir)
    $path = Join-Path $SourceDir 'autounattend.xml'
    if (-not (Test-Path -LiteralPath $path)) { return }
    try {
        $xml = New-Object System.Xml.XmlDocument
        $xml.XmlResolver = $null     # nothing outside the file is read
        $stream = [System.IO.File]::OpenRead($path)
        try { $xml.Load($stream) } finally { $stream.Dispose() }
        # Only numbers in the image file of this ISO count. Without a Path, that is the one an OSImage
        # means; a DataImage always has a Path. A Path can name another file, or the one of this ISO:
        # with any drive letter, or relative to the folder Setup runs in, which is \sources.
        $ofThisIso = '^(([a-z]:)?[\\/])?(\.\.?[\\/])*sources[\\/]install\.(wim|esd|swm)$|^(\.[\\/])?install\.(wim|esd|swm)$'
        $numbers = @(foreach ($from in $xml.SelectNodes("//*[local-name()='InstallFrom']")) {
            $node = $from.SelectSingleNode("*[local-name()='Path']")
            $file = if ($node) { $node.InnerText.Trim() }
            $isThisIso = if ($file) { $file -match $ofThisIso } else { $from.ParentNode.LocalName -eq 'OSImage' }
            if (-not $isThisIso) { continue }
            foreach ($m in $from.SelectNodes("*[local-name()='MetaData']")) {
                $key = $m.SelectSingleNode("*[local-name()='Key']"); $value = $m.SelectSingleNode("*[local-name()='Value']")
                if ($key -and $value -and $key.InnerText.Trim() -eq '/IMAGE/INDEX') { $value.InnerText.Trim() }
            }
        })
        $settings = @(foreach ($e in $xml.SelectNodes('//*[not(*)]')) { "$($e.LocalName)=$($e.InnerText.Trim())" }) -join ' '
    } catch {
        Write-CoreWarning "The autounattend.xml of the source could not be read ($($_.Exception.GetBaseException().Message.TrimEnd('.'))). It is in the ISO as it was, and Windows Setup may stop at it."
        return
    }
    $other = @($numbers | Where-Object { $_ -match '^\d+$' -and $_ -notmatch '^0*1$' } | Select-Object -Unique)
    # Every setting of that file, in its order, and nothing else: one that somebody changed is theirs.
    $isOld = $settings -cmatch '^HideOnlineAccountScreens=\w+ ConfigureChatAutoInstall=\w+ WillShowUI=OnError Compact=\w+ WillShowUI=OnError Key=/IMAGE/INDEX Value=\d+ Key=$'
    if (-not $other.Count -and -not $isOld) { return }
    Remove-Item -LiteralPath $path -Force     # files from an ISO are read-only
    if (-not $other.Count) {
        Write-CoreWarning 'The source has an autounattend.xml that version 1.0.31 or older of this app wrote. With it, the first-start script of this ISO would not run on a PC that came with Windows, so the file was left out. The source itself was not changed.'
        return
    }
    Write-CoreWarning "The source has an autounattend.xml that asks Windows Setup for edition number $($other -join ' and '). This ISO has only number 1, so the file was left out. The source itself was not changed."
}

# DISM /Export-Image wrapper. Used during a Core build:
#   1. install.wim -> install2.wim with /Compress:max (intermediate, standard build)
#      or /Compress:fast (FastBuild — narrows to single edition without paying LZX cost)
#   2. install2.wim (renamed install.wim) -> install.esd with /Compress:recovery (final,
#      standard build only — FastBuild skips this entirely since narrowing already happened)
# /Compress values: 'max' (LZX, smallest), 'recovery' (LZMS, even smaller, slower),
# 'fast' (XPRESS, ~5-8x faster than max, modest size penalty), 'none' (no compression).
# Throws on non-zero exit. Caller is responsible for the rename + cleanup.
function Invoke-Tiny11CoreImageExport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceImageFile,
        [Parameter(Mandatory)][string]$DestinationImageFile,
        [Parameter(Mandatory)][int]$SourceIndex,
        [Parameter(Mandatory)][ValidateSet('max', 'recovery', 'fast', 'none')][string]$Compress
    )

    $result = Invoke-CoreDism -Arguments @(
        '/English',
        '/Export-Image',
        "/SourceImageFile:$SourceImageFile",
        "/SourceIndex:$SourceIndex",
        "/DestinationImageFile:$DestinationImageFile",
        "/Compress:$Compress",
        '/CheckIntegrity'
    )
    if ($result.ExitCode -ne 0) {
        throw "DISM /Export-Image $SourceImageFile -> $DestinationImageFile (Compress:$Compress) failed (exit $($result.ExitCode)): $($result.Output)"
    }
}

# Returns the SetupComplete.cmd script content. Microsoft Windows Setup runs this
# script once at first user-side boot, after OOBE completes, in SYSTEM context with
# elevated rights. On a PC with an OEM product key Setup skips it (except on Enterprise);
# there the answer file from New-Tiny11FirstLogonUnattendXml runs it at the first sign-in,
# with the rights of that administrator. Four responsibilities:
#
#   1. /Cleanup-Image /StartComponentCleanup /ResetBase — finishes the offline-image
#      cleanup that can't run offline on 25H2+ ISOs (CBS pre-staged "pending content"
#      blocks every offline variant with 0x800f0806; /RevertPendingActions only
#      schedules the revert for next boot rather than executing).
#
#   2. Re-disable Windows Update services (wuauserv, UsoSvc, WaaSMedicSvc) via
#      sc config + sc stop + reg add (redundant mechanisms). Handles the first-boot
#      window before the scheduled task fires (which has a 2-min boot delay).
#
#   3. Register the "tiny11options\Keep WU Disabled" scheduled task via
#      `schtasks /create /xml`. The task XML is at <same dir>\tiny11-wu-enforce.xml;
#      task references the script at <same dir>\tiny11-wu-enforce.ps1 by absolute path.
#
#   4. Run tiny11-wu-enforce.ps1 once immediately so the full WUB recipe re-applies
#      at first-boot time rather than waiting for the 2-min boot delay on the next reboot.
#
# The cmd script logs to %SystemDrive%\Windows\Logs\tiny11-postboot.log and self-deletes
# after running. The .ps1 and .xml stay — the scheduled task references the .ps1 by
# absolute path; deleting it would break recurring enforcement.
function New-Tiny11CorePostBootCleanupScript {
    [CmdletBinding()]
    param([switch]$IncludePostBootCleanupRegistration)

    # Heredoc is single-quoted to prevent PowerShell variable expansion of CMD's %VAR% tokens.
    $base = (New-Tiny11SetupCompleteOpening) + @'
:: tiny11options post-boot cleanup
:: Generated by Invoke-Tiny11CoreBuildPipeline (src/Tiny11.Core.psm1).
:: Runs once at first boot:
::   1. Performs /Cleanup-Image /StartComponentCleanup /ResetBase (deferred from offline)
::   2. Re-disables WU services that Windows OOBE flipped back to Manual
:: Logs to %SystemDrive%\Windows\Logs\tiny11-postboot.log. Self-deletes after running.

set TINY11_LOG=%SystemDrive%\Windows\Logs\tiny11-postboot.log
if not exist "%SystemDrive%\Windows\Logs" mkdir "%SystemDrive%\Windows\Logs" >nul 2>&1

echo [tiny11options] Post-boot cleanup starting at %date% %time% > "%TINY11_LOG%"
echo. >> "%TINY11_LOG%"

'@ + (New-Tiny11ImageSetupCompleteCall) + @'

echo [tiny11options] dism /online /Cleanup-Image /StartComponentCleanup /ResetBase >> "%TINY11_LOG%"
dism /online /English /Cleanup-Image /StartComponentCleanup /ResetBase >> "%TINY11_LOG%" 2>&1
echo [tiny11options] dism exited with %ERRORLEVEL% >> "%TINY11_LOG%"
echo. >> "%TINY11_LOG%"

echo [tiny11options] Re-disabling WU services post-OOBE (wuauserv / UsoSvc / WaaSMedicSvc) >> "%TINY11_LOG%"
sc config wuauserv     start= disabled >> "%TINY11_LOG%" 2>&1
sc config UsoSvc       start= disabled >> "%TINY11_LOG%" 2>&1
sc config WaaSMedicSvc start= disabled >> "%TINY11_LOG%" 2>&1
sc stop   wuauserv     >> "%TINY11_LOG%" 2>&1
sc stop   UsoSvc       >> "%TINY11_LOG%" 2>&1
sc stop   WaaSMedicSvc >> "%TINY11_LOG%" 2>&1
reg add "HKLM\SYSTEM\CurrentControlSet\Services\wuauserv" /v Start /t REG_DWORD /d 4 /f >> "%TINY11_LOG%" 2>&1
echo [tiny11options] Resolved state via sc qc wuauserv: >> "%TINY11_LOG%"
sc qc wuauserv >> "%TINY11_LOG%" 2>&1
echo. >> "%TINY11_LOG%"

echo [tiny11options] Registering Keep-WU-Disabled scheduled task >> "%TINY11_LOG%"
schtasks /create /xml "%SystemDrive%\Windows\Setup\Scripts\tiny11-wu-enforce.xml" /tn "tiny11options\Keep WU Disabled" /f >> "%TINY11_LOG%" 2>&1
echo [tiny11options] schtasks exited with %ERRORLEVEL% >> "%TINY11_LOG%"
echo. >> "%TINY11_LOG%"

echo [tiny11options] Running tiny11-wu-enforce.ps1 once immediately (so we don't wait for next boot) >> "%TINY11_LOG%"
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "%SystemDrive%\Windows\Setup\Scripts\tiny11-wu-enforce.ps1" >> "%TINY11_LOG%" 2>&1
echo [tiny11options] enforce.ps1 exited with %ERRORLEVEL% >> "%TINY11_LOG%"
echo. >> "%TINY11_LOG%"
'@

    $cleanupBlock = @'
echo [tiny11options] Registering Post-Boot Cleanup scheduled task >> "%TINY11_LOG%"
schtasks /create /xml "%SystemDrive%\Windows\Setup\Scripts\tiny11-cleanup.xml" /tn "tiny11options\Post-Boot Cleanup" /f >> "%TINY11_LOG%" 2>&1
echo [tiny11options] cleanup-task schtasks exited with %ERRORLEVEL% >> "%TINY11_LOG%"
echo. >> "%TINY11_LOG%"

echo [tiny11options] Running tiny11-cleanup.ps1 once immediately (so we don't wait for next trigger) >> "%TINY11_LOG%"
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "%SystemDrive%\Windows\Setup\Scripts\tiny11-cleanup.ps1" >> "%TINY11_LOG%" 2>&1
echo [tiny11options] cleanup.ps1 exited with %ERRORLEVEL% >> "%TINY11_LOG%"
echo. >> "%TINY11_LOG%"
'@

    $tail = @'
echo [tiny11options] Post-boot cleanup completed at %date% %time% >> "%TINY11_LOG%"

:: Self-cleanup: remove this script so it doesn't run on any subsequent Setup pass.
:: The .ps1 and .xml files in the same directory STAY -- the scheduled task references the .ps1
:: by absolute path, so it must persist for the recurring task to fire.
del /F /Q "%~f0"
'@

    if ($IncludePostBootCleanupRegistration) {
        "$base`n$cleanupBlock`n$tail"
    } else {
        "$base`n$tail"
    }
}

# Returns the tiny11-wu-enforce.ps1 script content. Installed alongside SetupComplete.cmd
# and registered as the "tiny11options\Keep WU Disabled" scheduled task. Runs at boot+2min,
# every minute, daily at 03:00, on every installed update (WindowsUpdateClient event ID 19)
# and on every service start-type change (event ID 7040). Idempotent — when state is already correct, every check is a
# Test-Path/Get-ItemProperty read-and-skip; fast common-case no-op.
function New-Tiny11CoreWuEnforceScript {
    [CmdletBinding()]
    param()

    @'
# tiny11-wu-enforce.ps1 — Re-applies the WUB recipe (service disable + scheduled-task
# removal + IFEO blocks + process kill) on every boot, every minute, daily, and on WU events.
# Generated by New-Tiny11CoreWuEnforceScript (src/Tiny11.Core.psm1).
#
# Idempotent: when state is already correct, every check is a fast read-and-skip.
# Logs each correction and failure (with before/after), and one summary line per run, to
# %SystemDrive%\Windows\Logs\tiny11-wu-enforce.log. Rotates to .log.1 when the active
# log reaches 5000 lines (~3.5 days at the PT1M cadence); prior .log.1 is dropped.
# Max disk footprint: 2 files * ~5000 lines (3.5 to 7 days of history).
# A failure that comes back in every run is written once per log file; after that it is only
# counted in the summary line. The failures of the last run are in tiny11-wu-enforce.failures.
# Ends with 1 when something failed, which Task Scheduler shows as the last result.
# Checks that find nothing to do go to standard output only: SetupComplete.cmd keeps those of
# the first run in tiny11-postboot.log.

$ErrorActionPreference = 'Continue'
$logPath       = "$env:SystemDrive\Windows\Logs\tiny11-wu-enforce.log"
$logPathBackup = "$env:SystemDrive\Windows\Logs\tiny11-wu-enforce.log.1"
$failuresPath  = "$env:SystemDrive\Windows\Logs\tiny11-wu-enforce.failures"
$logDir        = Split-Path -Parent $logPath
if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

# Log rotation: if active log has >= 5000 lines, move it to .log.1 (replacing any
# prior backup). Caps disk footprint at 2 files. Rotation failures are swallowed
# silently — enforcement is the priority, logging is best-effort.
if (Test-Path -LiteralPath $logPath) {
    try {
        $lineCount = ([System.IO.File]::ReadAllLines($logPath)).Length
        if ($lineCount -ge 5000) {
            if (Test-Path -LiteralPath $logPathBackup) {
                Remove-Item -LiteralPath $logPathBackup -Force -ErrorAction SilentlyContinue
            }
            Move-Item -LiteralPath $logPath -Destination $logPathBackup -Force -ErrorAction SilentlyContinue
        }
    } catch {
        # Rotation failure shouldn't break enforcement; swallow.
    }
}

$script:alreadyCorrect = 0
$script:corrected      = 0
$script:failed         = 0
$script:repeated       = 0
$script:bannerWritten  = $false
$script:failures       = @()

# What failed in the last run too. A new log file starts without it, so that every log file says
# what failed and not only how often.
$knownFailures = @()
if (Test-Path -LiteralPath $logPath) { $knownFailures = @(Get-Content -LiteralPath $failuresPath -Encoding UTF8 -ErrorAction SilentlyContinue) }

function Write-EnforceLog {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
}
function Write-EnforceEvent {
    # The opening banner is written only for a run that has something to report.
    param([string]$Message)
    if (-not $script:bannerWritten) { Write-EnforceLog '==== tiny11-wu-enforce triggered ===='; $script:bannerWritten = $true }
    Write-EnforceLog $Message
}
function Write-EnforceOk      { param([string]$Message) $script:alreadyCorrect++; $Message }
function Write-EnforceChange  { param([string]$Message) $script:corrected++; Write-EnforceEvent $Message }
function Write-EnforceFailure {
    # At one line a minute, a failure that stays would push everything else out of the log.
    param([string]$Message)
    $Message = $Message -replace '\s*[\r\n]+\s*', ' '
    $script:failed++
    $script:failures += $Message
    if ($knownFailures -contains $Message) { $script:repeated++ } else { Write-EnforceEvent $Message }
}

# --- 1. Service start types ---
# WUB Service_List target values: 4=Disabled, 3=Manual.
# UsoSvc=Manual per WUB (Disabled breaks Windows internals).
$serviceTargets = [ordered]@{
    'wuauserv'        = 4
    'dosvc'           = 4
    'WaaSMedicSvc'    = 4
    'UsoSvc'          = 3
    'InstallService'  = 4
}
foreach ($svc in $serviceTargets.Keys) {
    $svcKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$svc"
    if (-not (Test-Path -LiteralPath $svcKey)) {
        Write-EnforceOk "  service $svc absent (offline-deleted; skipped)"
        continue
    }
    $expected = $serviceTargets[$svc]
    $current  = (Get-ItemProperty -LiteralPath $svcKey -Name Start -ErrorAction SilentlyContinue).Start
    if ($current -eq $expected) {
        Write-EnforceOk "  service $svc Start=$expected already"
    } else {
        try {
            Set-ItemProperty -LiteralPath $svcKey -Name Start -Value $expected -ErrorAction Stop
            Write-EnforceChange "  service $svc Start CORRECTED: $current -> $expected"
        } catch {
            Write-EnforceFailure "  service $svc Start correction FAILED: $($_.Exception.Message)"
        }
    }
    if ($expected -eq 4) {
        $svcObj = Get-Service -Name $svc -ErrorAction SilentlyContinue
        if ($svcObj -and $svcObj.Status -eq 'Running') {
            try {
                Stop-Service -Name $svc -Force -ErrorAction Stop
                Write-EnforceChange "  service $svc STOPPED (was running)"
            } catch {
                Write-EnforceFailure "  service $svc stop FAILED: $($_.Exception.Message)"
            }
        }
    }
}

# --- 2. Scheduled task folders ---
# The Task Scheduler keeps its tasks in the registry (TaskCache). The files under System32\Tasks
# are only a copy: with them deleted, a task stays registered and goes on firing. So a task is
# unregistered through the Task Scheduler. Get-ScheduledTask loads a module, which takes too long
# for every minute, so the registry says first whether there is anything to do.
$taskTree = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tree'
$taskDefinitions = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tasks'
function Get-RegisteredTask {
    # The full names of the tasks at or below a folder; throws when the registry cannot be read.
    # A task has the value Id and a folder has none, so a folder key that stays behind empty, as
    # it does after its last task is unregistered, counts as nothing. So does a name whose Id has
    # no definition: it cannot start, and the Task Scheduler does not list it. Test-Path
    # says yes for a definition whose reading is refused, so such a task still counts.
    param([string]$Folder)
    $key = "$taskTree\$Folder"
    if (-not (Test-Path -LiteralPath $key)) { return }
    foreach ($item in Get-ChildItem -LiteralPath $key -Recurse -ErrorAction Stop) {
        $id = $item.GetValue('Id')
        if ($id -and (Test-Path -LiteralPath "$taskDefinitions\$id")) {
            '\' + ($item.Name -split '\\TaskCache\\Tree\\', 2)[1]
        }
    }
}
$taskFolders = @(
    'Microsoft\Windows\WindowsUpdate',
    'Microsoft\Windows\UpdateOrchestrator',
    'Microsoft\Windows\WaaSMedic'
)
foreach ($folder in $taskFolders) {
    try {
        $registered = @(Get-RegisteredTask -Folder $folder)
        if ($registered.Count -gt 0) {
            $listed = @(); $reported = @(); $reason = ''
            try { $listed = @(Get-ScheduledTask -TaskPath "\$folder\*" -ErrorAction Stop) }
            catch {
                if ($_.CategoryInfo.Category -ne 'ObjectNotFound') { throw }
                $reason = ": $($_.Exception.Message)"
            }
            foreach ($t in $listed) {
                $task = "$($t.TaskPath)$($t.TaskName)"
                try {
                    Unregister-ScheduledTask -TaskPath $t.TaskPath -TaskName $t.TaskName -Confirm:$false -ErrorAction Stop
                    Write-EnforceChange "  task $task UNREGISTERED (was registered again)"
                } catch {
                    $reported += $task
                    Write-EnforceFailure "  task $task unregister FAILED: $($_.Exception.Message)"
                }
            }
            # What is still in the registry decides, not that nothing threw. The files of such a
            # task stay: without them it would look removed.
            $left = @(Get-RegisteredTask -Folder $folder)
            foreach ($task in $left) {
                if ($reported -notcontains $task) { Write-EnforceFailure "  task $task is still registered$reason" }
            }
            if ($left.Count -gt 0) { continue }
        }
    } catch {
        Write-EnforceFailure "  task-folder $folder check FAILED: $($_.Exception.Message)"
        continue
    }
    # Files with no registered task: left by a build, or by the unregistering above.
    $tasksPath = "$env:SystemRoot\System32\Tasks\$folder"
    if (Test-Path -LiteralPath $tasksPath) {
        try {
            Remove-Item -LiteralPath $tasksPath -Recurse -Force -ErrorAction Stop
            Write-EnforceChange "  task-folder $folder REMOVED (was recreated)"
        } catch {
            Write-EnforceFailure "  task-folder $folder remove FAILED: $($_.Exception.Message)"
        }
    } elseif ($registered.Count -eq 0) {
        Write-EnforceOk "  task-folder $folder absent (no-op)"
    }
}

# --- 3. IFEO Debugger entries ---
$ifeoExes = @(
    'WaaSMedic.exe','WaasMedicAgent.exe','Windows10Upgrade.exe','Windows10UpgraderApp.exe',
    'UpdateAssistant.exe','UsoClient.exe','remsh.exe','EOSnotify.exe','SihClient.exe',
    'InstallAgent.exe','MusNotification.exe','MusNotificationUx.exe','MoNotificationUx.exe'
)
$ifeoBase = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options'
foreach ($exe in $ifeoExes) {
    $key = Join-Path $ifeoBase $exe
    if (-not (Test-Path -LiteralPath $key)) {
        try { New-Item -Path $key -Force -ErrorAction Stop | Out-Null }
        catch { Write-EnforceFailure "  IFEO $exe key-create FAILED: $($_.Exception.Message)"; continue }
    }
    $current = (Get-ItemProperty -LiteralPath $key -Name Debugger -ErrorAction SilentlyContinue).Debugger
    if ($current -eq 'systray.exe') {
        Write-EnforceOk "  IFEO $exe Debugger=systray.exe already"
    } else {
        try {
            Set-ItemProperty -LiteralPath $key -Name Debugger -Value 'systray.exe' -Type String -ErrorAction Stop
            Write-EnforceChange "  IFEO $exe Debugger CORRECTED: '$current' -> 'systray.exe'"
        } catch {
            Write-EnforceFailure "  IFEO $exe Debugger correction FAILED: $($_.Exception.Message)"
        }
    }
}

# --- 4. Process kill (catch anything that slipped through IFEO) ---
$killList = @('WaaSMedic','WaasMedicAgent','MusNotification','MusNotificationUx','MoNotificationUx','MoUsoCoreWorker','UsoClient')
foreach ($procName in $killList) {
    $procs = Get-Process -Name $procName -ErrorAction SilentlyContinue
    if ($procs) {
        try {
            $procs | Stop-Process -Force -ErrorAction Stop
            Write-EnforceChange "  process $procName KILLED ($($procs.Count) instance(s))"
        } catch {
            Write-EnforceFailure "  process $procName kill FAILED: $($_.Exception.Message)"
        }
    }
}

# Written only when it changed, because this runs every minute.
if ($script:failures.Count -eq 0) {
    if (Test-Path -LiteralPath $failuresPath) { Remove-Item -LiteralPath $failuresPath -Force -ErrorAction SilentlyContinue }
} elseif (($script:failures -join "`n") -ne ($knownFailures -join "`n")) {
    Set-Content -LiteralPath $failuresPath -Value $script:failures -Encoding UTF8 -ErrorAction SilentlyContinue
}

$again = if ($script:repeated -gt 0) { " ($($script:repeated) as before, see above)" } else { '' }
Write-EnforceLog "==== tiny11-wu-enforce done: $($script:alreadyCorrect) already correct, $($script:corrected) corrected, $($script:failed) failed$again ===="
if ($script:failed -gt 0) { exit 1 }
exit 0
'@
}

# Returns the tiny11-wu-enforce.xml scheduled task definition. Registers as
# "tiny11options\Keep WU Disabled". Five triggers:
#   1. BootTrigger PT2M delay — catches whatever Windows OOBE/post-OOBE does at boot
#   2. TimeTrigger PT1M Repetition — fires every 60 seconds forever; the guaranteed
#      enforcement mechanism. Phase 7 C4 empirically showed the event-driven trigger
#      (#5 below) doesn't reliably fire for wuauserv state changes even though those
#      events ARE logged to System; the TimeTrigger is the proven safety net.
#   3. CalendarTrigger daily 03:00 — catches mid-day restorations
#   4. EventTrigger WindowsUpdateClient EventID 19 — fires on CU install. Sources disagree
#      on whether Windows writes it to the System log or to the Operational log, so it
#      listens on both.
#   5. EventTrigger System / Service Control Manager EventID 7040 — fires within
#      seconds of ANY service start type change (best-effort; see #2 above).
# Runs as SYSTEM with HighestAvailable privilege. 10-min ExecutionTimeLimit
# (rarely needed — script is fast).
function New-Tiny11CoreWuEnforceTaskXml {
    [CmdletBinding()]
    param()

    @'
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Date>2026-05-10T00:00:00</Date>
    <Author>tiny11options</Author>
    <Description>Re-applies the WUB recipe (service disable / scheduled-task removal / IFEO blocks / process kill) on every boot + daily + on WU events. Idempotent fast no-op when state is already correct.</Description>
    <URI>\tiny11options\Keep WU Disabled</URI>
  </RegistrationInfo>
  <Triggers>
    <BootTrigger>
      <Enabled>true</Enabled>
      <Delay>PT2M</Delay>
    </BootTrigger>
    <TimeTrigger>
      <StartBoundary>2026-01-01T00:00:00</StartBoundary>
      <Enabled>true</Enabled>
      <Repetition>
        <Interval>PT1M</Interval>
        <StopAtDurationEnd>false</StopAtDurationEnd>
      </Repetition>
    </TimeTrigger>
    <CalendarTrigger>
      <StartBoundary>2026-01-01T03:00:00</StartBoundary>
      <Enabled>true</Enabled>
      <ScheduleByDay>
        <DaysInterval>1</DaysInterval>
      </ScheduleByDay>
    </CalendarTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name='Microsoft-Windows-WindowsUpdateClient'] and (EventID=19)]]&lt;/Select&gt;&lt;Select Path="Microsoft-Windows-WindowsUpdateClient/Operational"&gt;*[System[(EventID=19)]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name='Service Control Manager'] and (EventID=7040)]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>S-1-5-18</UserId>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <ExecutionTimeLimit>PT10M</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>powershell.exe</Command>
      <Arguments>-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\Windows\Setup\Scripts\tiny11-wu-enforce.ps1"</Arguments>
    </Exec>
  </Actions>
</Task>
'@
}

# Installs the post-boot cleanup artifacts into the mounted image. One at
# <mount>\Windows\Panther\unattend.xml, which starts SetupComplete.cmd at the first sign-in
# where Windows Setup skipped it, and three at <mount>\Windows\Setup\Scripts\:
#   - SetupComplete.cmd            (ASCII, CRLF — cmd.exe convention)
#   - tiny11-wu-enforce.ps1        (UTF-8 + BOM — PS 5.1 reads BOM-less as Windows-1252)
#   - tiny11-wu-enforce.xml        (UTF-16 LE + BOM — Task Scheduler convention)
# Creates the parent directory if missing.
function Install-Tiny11CorePostBootCleanup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$MountDir,
        [object]    $PostBootCleanupCatalog,
        [hashtable] $PostBootCleanupResolvedSelections,
        [bool]      $PostBootCleanupEnabled = $true
    )

    $scriptDir = Join-Path $MountDir 'Windows\Setup\Scripts'
    foreach ($f in 'SetupComplete.cmd', 'SetupComplete.orig.cmd', 'tiny11-wu-enforce.ps1', 'tiny11-wu-enforce.xml', 'tiny11-cleanup.ps1', 'tiny11-cleanup.xml') {
        Assert-Tiny11InsideImage -ImageRoot $MountDir -Path (Join-Path $scriptDir $f) -IncludeTarget
    }
    Assert-Tiny11InsideImage -ImageRoot $MountDir -Path (Join-Path $MountDir 'Windows\Panther\unattend.xml') -IncludeTarget
    if (-not (Test-Path -LiteralPath $scriptDir)) {
        New-Item -ItemType Directory -Path $scriptDir -Force | Out-Null
    }

    # Whether to ALSO write the v1.0.1 cleanup files + extend SetupComplete with cleanup-task registration
    $writeCleanupFiles = $PostBootCleanupEnabled -and $PostBootCleanupCatalog -and $PostBootCleanupResolvedSelections

    # A4 W3: surface the silent no-op. Gate on the caller opting in to
    # cleanup-aware mode (by passing ANY cleanup-related param) so the
    # legacy `Install-Tiny11CorePostBootCleanup -MountDir X` call site
    # (wu-enforce-only, default $PostBootCleanupEnabled=$true) stays quiet.
    # Only warn when the caller signals cleanup intent but the data is
    # incomplete -- the real footgun the audit flagged.
    $cleanupAware = $PSBoundParameters.ContainsKey('PostBootCleanupEnabled') -or
                    $PSBoundParameters.ContainsKey('PostBootCleanupCatalog') -or
                    $PSBoundParameters.ContainsKey('PostBootCleanupResolvedSelections')
    if ($cleanupAware -and $PostBootCleanupEnabled -and (-not $PostBootCleanupCatalog -or -not $PostBootCleanupResolvedSelections)) {
        Write-Warning "Install-Tiny11CorePostBootCleanup: PostBootCleanupEnabled is `$true but PostBootCleanupCatalog or PostBootCleanupResolvedSelections is missing; tiny11-cleanup.{ps1,xml} will NOT be written (the wu-enforce task is unaffected)."
    }

    # 0. Panther\unattend.xml. Windows Setup caches a user's own answer file (for example from a
    # USB stick) in the same place, over this one, so the user's file wins. One the source image
    # already carries stays too.
    $pantherDir = Join-Path $MountDir 'Windows\Panther'
    $answerPath = Join-Path $pantherDir 'unattend.xml'
    if ((Test-Path -LiteralPath $answerPath) -and -not (Test-Tiny11OwnFile -Path $answerPath)) {
        Write-Warning "This image already has its own Windows\Panther\unattend.xml, which is kept. On a PC with an OEM product key, nothing will start the tiny11options first-boot script."
    } else {
        if (-not (Test-Path -LiteralPath $pantherDir)) { New-Item -ItemType Directory -Path $pantherDir -Force | Out-Null }
        $answerContentCRLF = ((New-Tiny11FirstLogonUnattendXml) -split "`r?`n") -join "`r`n"
        [System.IO.File]::WriteAllText($answerPath, $answerContentCRLF, [System.Text.UTF8Encoding]::new($false))
    }

    # 1. SetupComplete.cmd
    Save-Tiny11ImageSetupComplete -ScriptsDir $scriptDir
    $cmdPath = Join-Path $scriptDir 'SetupComplete.cmd'
    $cmdContent = New-Tiny11CorePostBootCleanupScript -IncludePostBootCleanupRegistration:$writeCleanupFiles
    $cmdContentCRLF = ($cmdContent -split "`r?`n") -join "`r`n"
    [System.IO.File]::WriteAllText($cmdPath, $cmdContentCRLF, [System.Text.Encoding]::ASCII)

    # 2. tiny11-wu-enforce.ps1
    $ps1Path = Join-Path $scriptDir 'tiny11-wu-enforce.ps1'
    $ps1Content = New-Tiny11CoreWuEnforceScript
    $ps1ContentCRLF = ($ps1Content -split "`r?`n") -join "`r`n"
    # v1.0.8 audit INFO ps-modules I12: [System.Text.Encoding]::UTF8 has
    # runtime-dependent BOM behavior (.NET FW writes WITH BOM; .NET 5+ WITHOUT).
    # PS 5.1 readers expect BOM; without it they treat the file as Windows-1252
    # and mangle multi-byte chars. Use explicit UTF8Encoding($true) for
    # symmetry with Tiny11.PostBoot.psm1's correct pattern.
    [System.IO.File]::WriteAllText($ps1Path, $ps1ContentCRLF, [System.Text.UTF8Encoding]::new($true))

    # 3. tiny11-wu-enforce.xml
    $xmlPath = Join-Path $scriptDir 'tiny11-wu-enforce.xml'
    $xmlContent = New-Tiny11CoreWuEnforceTaskXml
    $xmlContentCRLF = ($xmlContent -split "`r?`n") -join "`r`n"
    [System.IO.File]::WriteAllText($xmlPath, $xmlContentCRLF, [System.Text.Encoding]::Unicode)

    # 4. tiny11-cleanup.{ps1,xml} (NEW for v1.0.1) -- only when enabled + selections provided
    if ($writeCleanupFiles) {
        $cleanupPs1 = New-Tiny11PostBootCleanupScript -Catalog $PostBootCleanupCatalog -ResolvedSelections $PostBootCleanupResolvedSelections
        [System.IO.File]::WriteAllText(
            (Join-Path $scriptDir 'tiny11-cleanup.ps1'),
            $cleanupPs1,
            [System.Text.UTF8Encoding]::new($true))

        $cleanupXml = New-Tiny11PostBootTaskXml
        [System.IO.File]::WriteAllText(
            (Join-Path $scriptDir 'tiny11-cleanup.xml'),
            $cleanupXml,
            [System.Text.Encoding]::Unicode)
    } else {
        # A4 W4: scrub any prior tiny11-cleanup.{ps1,xml} that an earlier
        # cleanup-enabled build wrote. SetupComplete.cmd is unconditionally
        # overwritten above so it doesn't need stale handling here; only the
        # cleanup-specific artifacts do.
        foreach ($f in 'tiny11-cleanup.ps1','tiny11-cleanup.xml') {
            $p = Join-Path $scriptDir $f
            if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
        }
    }

    Write-Verbose "Installed post-boot cleanup artifacts at $scriptDir"
}

# The destructive WinSxS wipe — Core's signature operation.
# Sequence:
#   1. takeown + icacls on <scratch>\Windows\WinSxS (recursive, ~5 min)
#   2. Create <scratch>\Windows\WinSxS_edit
#   3. For each pattern in the architecture-specific keep-list, copy
#      matching subdirs (or top-level dirs like Catalogs/Manifests) from
#      WinSxS into WinSxS_edit
#   4. Delete <scratch>\Windows\WinSxS recursively
#   5. Rename <scratch>\Windows\WinSxS_edit to WinSxS
#
# Failure modes:
#   - Zero patterns matched anywhere in WinSxS, or no servicing stack of
#     the image's architecture was kept -> throw before anything is
#     deleted (architecture mismatch or unexpected ISO layout; better to
#     fail loudly than produce a corrupted image)
#   - A copy, the delete or the rename fails -> throw; the caller discards
#   - Mid-flight cancel -> non-resumable state; cleanup-command UI guides
#     user recovery (documented in build-progress + build-failed UIs)
function Invoke-Tiny11CoreWinSxsWipe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ScratchDir,
        [Parameter(Mandatory)][ValidateSet('amd64', 'arm64')][string]$Architecture
    )
    Assert-Tiny11InsideImage -ImageRoot $ScratchDir -Path (Join-Path $ScratchDir 'Windows\WinSxS') -IncludeTarget
    Assert-Tiny11InsideImage -ImageRoot $ScratchDir -Path (Join-Path $ScratchDir 'Windows\WinSxS_edit') -IncludeTarget     # the step writes there
    # Nor may it be there as a folder: a link IN it, with the name of one that is copied, would lead out of the image.
    $edit = Join-Path $ScratchDir 'Windows\WinSxS_edit'
    if (Get-Item -LiteralPath $edit -Force -ErrorAction SilentlyContinue) { throw "'$edit' is in the image already. The build makes this folder itself, and no plain Windows image has it, so nothing was written to it. The source is not a plain Windows image." }
    # By a short path: WinSxS is the deepest folder that a build walks.
    Use-Tiny11ShortPath -Path (Join-Path $ScratchDir 'Windows\WinSxS') -Script { param($WinSxs) Invoke-WinSxsWipeStep -WindowsDir (Split-Path -Parent $WinSxs) -Architecture $Architecture }
}

function Get-CoreFolderTotal {
    param([Parameter(Mandatory)][string]$Path)
    # What is in a folder, as text to compare and to show. An unreadable part is an error.
    $folders = 0; $files = 0; $bytes = [long]0
    foreach ($item in Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction Stop) {
        if ($item -is [System.IO.DirectoryInfo]) { $folders++ } else { $files++; $bytes += $item.Length }
    }
    "$folders folders, $files files, $bytes bytes"
}

function Copy-WinSxsFolder {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$To)
    # Copies one kept folder, or throws. WinSxS is deleted afterwards, so a file that takeown or
    # icacls left out of reach must show here and not in the finished Windows. Like Copy-Item,
    # robocopy writes new files with the data, the attributes and the times (its default), and
    # neither links them to the old ones nor changes those; it also has no limit of 260 characters.
    $copy = Start-CoreProcess -FileName 'robocopy.exe' -Arguments @($From, $To, '/E', '/XJ', '/MT:8', '/R:2', '/W:5', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
    if ($copy.ExitCode -ge 8) { throw "WinSxS wipe: robocopy failed (exit $($copy.ExitCode)) copying '$From', so nothing was deleted: $(@($copy.Output -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 3) -join ' ')" }
    $there = Get-CoreFolderTotal -Path $From
    $here = Get-CoreFolderTotal -Path $To
    if ($there -ne $here) { throw "WinSxS wipe: '$From' was not copied completely, so nothing was deleted. It has $there; the copy has $here." }
}

function Invoke-WinSxsWipeStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WindowsDir,
        [Parameter(Mandatory)][ValidateSet('amd64', 'arm64')][string]$Architecture
    )

    # A module does not see its caller's preference, so it is set here: a WinSxS that was
    # only half deleted must never be committed.
    $ErrorActionPreference = 'Stop'

    $winSxs = Join-Path $WindowsDir 'WinSxS'
    $winSxsEdit = Join-Path $WindowsDir 'WinSxS_edit'
    $keepList = Get-Tiny11CoreWinSxsKeepList -Architecture $Architecture
    Write-CoreLog "WinSxS wipe: '$WindowsDir' is '$(Get-Tiny11RealPath -Text $WindowsDir)'"

    # Throws when a link could be left, and then nothing below runs.
    Remove-Tiny11FolderLink -Path $winSxs

    Write-Verbose "Taking ownership of $winSxs (recursive)..."
    Invoke-CoreTakeown -Path $winSxs -Recurse | Out-Null
    Invoke-CoreIcacls  -Path $winSxs -Recurse | Out-Null

    Write-Verbose "Creating $winSxsEdit..."
    New-Item -Path $winSxsEdit -ItemType Directory -Force | Out-Null

    $totalMatches = 0
    foreach ($pattern in $keepList) {
        $patternMatches = Get-ChildItem -LiteralPath $winSxs -Filter $pattern -Directory -ErrorAction SilentlyContinue
        if (-not $patternMatches) {
            # Not fatal, but in the log: a future Windows that renames a folder shows up here.
            Write-CoreLog "WinSxS keep-list: $pattern matched nothing"
            continue
        }
        foreach ($match in $patternMatches) {
            $totalMatches++
            $dest = Join-Path $winSxsEdit $match.Name
            Copy-WinSxsFolder -From $match.FullName -To $dest
        }
    }

    if ($totalMatches -eq 0) {
        # OOS-5 — fail loudly; upstream silently produces a corrupted image when zero keep-list patterns match.
        throw "WinSxS wipe: zero keep-list patterns matched any subdirectory under $winSxs (Architecture=$Architecture). Source ISO may not be a $Architecture Win11 image, or its WinSxS layout differs from the expected layout."
    }

    # Catalogs, FileMaps and Manifests are in the WinSxS of every architecture, so the count
    # above cannot see a wrong architecture. The servicing stack can.
    if (-not (Get-ChildItem -LiteralPath $winSxsEdit -Filter "${Architecture}_microsoft-windows-servicingstack_*" -Directory -ErrorAction SilentlyContinue)) {
        throw "WinSxS wipe: no $Architecture servicing stack was found under $winSxs, so nothing was deleted. Source ISO may not be a $Architecture Win11 image, or its WinSxS layout differs from the expected layout."
    }

    Write-Verbose "Deleting original WinSxS..."
    Remove-Item -LiteralPath $winSxs -Recurse -Force -ErrorAction Stop
    if (Test-Path -LiteralPath $winSxs) { throw "WinSxS wipe: '$winSxs' could not be deleted." }

    Write-Verbose "Renaming WinSxS_edit -> WinSxS..."
    Rename-Item -LiteralPath $winSxsEdit -NewName 'WinSxS' -ErrorAction Stop
}

# Top-level Core build orchestrator. Composes the 24 phases per spec §6.
# Emits build-progress markers to the supplied -ProgressCallback (the
# wrapper script wires this to Write-Marker JSON to STDOUT for the
# launcher's BuildHandlers forwarder).
#
# Reuses Tiny11.Hives (load/unload) and calls the Core-unique helpers
# in this module directly. Registry tweaks, filesystem removals, scheduled-
# task cleanup, and provisioned-appx removal all route through internal
# helpers rather than the catalog-pattern action modules — those modules
# use a different ($Action, $ScratchDir) dispatch convention designed for
# the catalog-driven build pipeline.
#
# Tests: tests/Tiny11.Core.Pipeline.Tests.ps1 runs this function against a
# simulated DISM and reg.exe. What Windows itself does with these calls is
# checked by the manual smoke C2-C5.
#
# The caller holds the build lock (Enter-Tiny11BuildLock): the wrapper script
# takes it before it opens the build log.
function Invoke-Tiny11CoreBuildPipeline {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][int]$ImageIndex,
        [Parameter(Mandatory)][string]$ScratchDir,
        [Parameter(Mandatory)][string]$OutputIso,
        [Parameter(Mandatory)][bool]$EnableNet35,
        [Parameter(Mandatory)][bool]$UnmountSource,
        [bool]$FastBuild = $false,
        [Parameter(Mandatory)][scriptblock]$ProgressCallback,
        [bool]$InstallPostBootCleanup = $true,
        $Catalog = $null,
        [hashtable]$ResolvedSelections = $null
    )

    # A module does not see its caller's preference: without this, a failed Remove-Item or
    # Rename-Item only prints an error and the build goes on.
    $ErrorActionPreference = 'Stop'
    $ScratchDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ScratchDir)
    $OutputIso  = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputIso)

    # First, because it reloads the modules below. Used for oscdimg and the output folder.
    Import-Module (Join-Path $PSScriptRoot 'Tiny11.Worker.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $PSScriptRoot 'Tiny11.Iso.psm1')   -Force -Global     # New-Tiny11OutputFolder, in Worker, needs it too
    Import-Module (Join-Path $PSScriptRoot 'Tiny11.Wim.psm1')   -Force
    # -Global: any -Force Hives reload risks demoting the module from
    # session-global to local scope per the B2 cascade-demotion model.
    # Inside a function body the demotion lands at function scope rather
    # than module scope, so blast radius is smaller than the original B2
    # case -- but the structural smell is identical and the fix is one
    # flag. See src/Tiny11.Actions.Registry.psm1's leading Hives import
    # for the same rule at module-load time.
    Import-Module (Join-Path $PSScriptRoot 'Tiny11.Hives.psm1') -Force -Global
    # A11/v1.0.3: Actions module needed for Invoke-Tiny11ApplyActions which
    # applies the user's catalog tweaks at offline build time. Pre-v1.0.3,
    # Core skipped offline catalog application (relied on the post-boot
    # cleanup task). With Core + -NoPostBootCleanup that meant the catalog
    # was NEVER applied; now both build paths apply at offline time and
    # the cleanup task remains the runtime re-enforcement layer.
    Import-Module (Join-Path $PSScriptRoot 'Tiny11.Actions.psm1') -Force -Global -DisableNameChecking

    Write-CoreLog '==== Invoke-Tiny11CoreBuildPipeline start ===='
    Write-CoreLog "Pipeline params: Source=$Source ImageIndex=$ImageIndex ScratchDir=$ScratchDir OutputIso=$OutputIso EnableNet35=$EnableNet35 UnmountSource=$UnmountSource FastBuild=$FastBuild"

    # THE RULE FOR EVERY FINALLY BLOCK BELOW: first everything that has to happen, then what there
    # is to say. On Ctrl+C the pipeline is already stopped when a finally block runs, and the
    # first output in it, a progress line or a warning, can end the block at once. try/catch does
    # not help.
    # Wrap ProgressCallback so every phase transition lands in the log without touching every call site.
    $userProgressCallback = $ProgressCallback
    $ProgressCallback = {
        param($p)
        Write-CoreLog "PHASE: $($p.phase) | $($p.step) | $($p.percent)%"
        & $userProgressCallback $p
    }.GetNewClosure()

    $sourceDir = Join-Path $ScratchDir 'source'
    $mountDir  = Join-Path $ScratchDir 'mount'
    $sxsSourcePath = Join-Path $sourceDir 'sources\sxs'

    # Phase 1: preflight — mount the source ISO (or accept a drive letter the
    # user already mounted), copy contents to scratch, dismount when copy is
    # done. We dismount immediately after the copy because the rest of the
    # build operates against the copied <scratch>\source tree, not the live
    # ISO mount.
    #
    # Mount-Tiny11Source returns DriveLetter as a single letter (e.g. "E");
    # we add the ":" + "\*" suffix to walk the whole mount root. If $Source
    # was already a drive letter, MountedByUs=false and there is no ISO path
    # to dismount.
    # v1.0.26: recover from a prior build that exited with hives still loaded / a WIM mount
    # abandoned (a stranded HKLM\z<Hive> bricks `reg load` on the next build with "Access is
    # denied"). Best-effort, never fatal.
    Clear-Tiny11StaleHives
    try { Clear-WindowsCorruptMountPoint | Out-Null } catch { Write-CoreWarning "Build preflight: Clear-WindowsCorruptMountPoint failed: $($_.Exception.Message)" }

    # Before anything is written: stops when one of the two folders is someone else's, and
    # clears what an earlier build of ours left in them.
    Assert-Tiny11IsoOutsideWorkDir -Source $Source -OutputPath $OutputIso -WorkDir $sourceDir, $mountDir
    Assert-Tiny11OutputSpace -Source $Source -OutputPath $OutputIso -TreeDir $sourceDir
    Initialize-Tiny11WorkDir -Path $mountDir, $sourceDir

    # Again, now that the folders are there: only then does Windows say that a path with another
    # name, on a drive made by subst for example, leads into one of them. The two empty folders
    # stay, as at every other stop from here on.
    Assert-Tiny11IsoOutsideWorkDir -Source $Source -OutputPath $OutputIso -WorkDir $sourceDir, $mountDir

    # What the last step needs, before the long work: a PC without internet, or an output
    # drive that is not there, fails now and not after half an hour.
    & $ProgressCallback @{ phase='preflight'; step='Resolving oscdimg.exe'; percent=1 }
    New-Tiny11OutputFolder -Source $Source -OutputPath $OutputIso
    $oscdimgCacheDir = Join-Path $ScratchDir 'oscdimg-cache'
    New-Item -ItemType Directory -Force -Path $oscdimgCacheDir | Out-Null
    $null = Resolve-Tiny11Oscdimg -CacheDir $oscdimgCacheDir

    & $ProgressCallback @{ phase='preflight'; step='Mounting source ISO'; percent=2 }
    $sourceMount = Mount-Tiny11Source -InputPath $Source
    try {
        $null = Get-Tiny11SourceImage -DriveLetter $sourceMount.DriveLetter     # stops at a source that no build can work on
        & $ProgressCallback @{ phase='preflight'; step='Copying Windows image to scratch'; percent=5 }
        Copy-Item -Path "$($sourceMount.DriveLetter):\*" -Destination $sourceDir -Recurse -Force
    } finally {
        # The user's own choice, so it also covers an ISO they had mounted before the build.
        if ($UnmountSource -and $sourceMount.IsoPath) {
            try { Dismount-Tiny11Source -IsoPath $sourceMount.IsoPath -MountedByUs:$sourceMount.MountedByUs -ForceUnmount:$true }
            catch { Write-CoreWarning "The source ISO could not be unmounted: $($_.Exception.Message)" }
        }
    }

    # Phase 2: preflight — mount install.wim
    & $ProgressCallback @{ phase='preflight'; step='Mounting install.wim for offline edit'; percent=10 }
    $installWim = Join-Path $sourceDir 'sources\install.wim'
    # An install.esd source is exported to a one-edition install.wim first; $wimIndex is
    # the selected edition's index in the file that gets mounted (1 after that export).
    $wimIndex = Convert-Tiny11InstallEsd -SourcesDir (Join-Path $sourceDir 'sources') -ImageIndex $ImageIndex

    # The Copy-Item from a mounted ISO inherits the read-only filesystem
    # attribute on copied files. DISM /Mount-Image with intent-to-modify
    # (no /ReadOnly) fails with 0xc1510111 ("You do not have permissions
    # to mount and modify this image") until ownership + ACL + RO bit are
    # cleared. Same fix upstream Coremaker applies before its install.wim
    # mount and that we already apply before the boot.wim mount in phase 21.
    Invoke-CoreTakeown -Path $installWim | Out-Null
    Invoke-CoreIcacls  -Path $installWim | Out-Null
    Set-ItemProperty -LiteralPath $installWim -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue

    $mountResult = Invoke-CoreDism -Arguments @('/English', '/Mount-Image', "/ImageFile:$installWim", "/Index:$wimIndex", "/MountDir:$mountDir")
    if ($mountResult.ExitCode -ne 0) { throw "DISM /Mount-Image failed: $($mountResult.Output)" }

    $pipelineSucceeded = $false
    try {
        # Emit a mount-state marker so the UI can surface the "Run cleanup automatically"
        # button on cancel/error. The marker carries the mount + source paths because the
        # cleanup script needs both; carrying them inline avoids JS having to derive paths
        # from $ScratchDir (which differs between Core and Worker layouts).
        & $ProgressCallback @{ phase='mount-state'; step="install.wim mounted at $mountDir"; percent=10; mountActive=$true; mountDir=$mountDir; sourceDir=$sourceDir }

        # Phase 3: detect language code from mounted image (used by system-package patterns).
        # See Get-Tiny11CoreLanguageCodeFromDismIntl for the BCP-47-aware regex and
        # the rationale for accepting longer tags than the legacy 5-char xx-XX form.
        $intl = Invoke-CoreDism -Arguments @('/English', "/Image:$mountDir", '/Get-Intl')
        $languageCode = Get-Tiny11CoreLanguageCodeFromDismIntl -DismIntlOutput $intl.Output

        # Phase 3b: detect architecture (upstream lines 92-105)
        $imageInfo = Invoke-CoreDism -Arguments @('/English', '/Get-WimInfo', "/wimFile:$installWim", "/index:$wimIndex")
        # Never assumed: the WinSxS wipe deletes everything that is not on this architecture's list.
        if ($imageInfo.ExitCode -ne 0 -or $imageInfo.Output -notmatch 'Architecture : (\S+)') {
            throw "The architecture of the image could not be read (dism /Get-WimInfo, exit $($imageInfo.ExitCode)): $($imageInfo.Output)"
        }
        $architecture = switch ($Matches[1]) {
            'x64'   { 'amd64' }
            'arm64' { 'arm64' }
            # OOS-9 — fail fast on unknown architecture; upstream silently continues with the unknown string and fails later opaquely.
            default { throw "Unsupported architecture: $_ (Core mode requires amd64 or arm64)" }
        }

        # Phase 3.5: best-effort pre-pipeline revert of pending CBS actions.
        # On 25H2+ ISOs the actual revert can't run offline — DISM responds "Revert of pending
        # actions will be attempted after the reboot" — so this call doesn't clear inherited
        # pending state on those builds. We retain it because: (a) it's cheap (~4s); (b) on
        # older images (Win10, Win11 23H2 and earlier) where pending state IS uncommitted-since-
        # last-boot, the revert may actually execute; (c) it provides a clean DISM session
        # marker before the heavy /Remove-Package work. The real cleanup for 25H2+ now happens
        # post-boot via SetupComplete.cmd injected at Phase 18 (Install-Tiny11CorePostBootCleanup).
        & $ProgressCallback @{ phase='preflight-revert-pending'; step='Reverting pending CBS actions (best-effort)'; percent=13 }
        $revertResult = Invoke-CoreDism -Arguments @('/English', "/image:$mountDir", '/Cleanup-Image', '/RevertPendingActions')
        if ($revertResult.ExitCode -ne 0) {
            Write-CoreWarning "DISM /Cleanup-Image /RevertPendingActions returned non-zero (exit $($revertResult.ExitCode)). Best-effort only; SetupComplete.cmd at Phase 18 handles cleanup post-boot."
        }

        # Phase 4: appx-removal (upstream lines 111-128)
        & $ProgressCallback @{ phase='appx-removal'; step="Removing provisioned apps"; percent=15 }
        # The apps of the catalog, here and not with its other actions in phase 9: before any hive of
        # the image is loaded, see Invoke-Tiny11AppRemoval. Then Core's own list.
        if ($Catalog -and $ResolvedSelections) {
            Invoke-Tiny11AppRemoval -Catalog $Catalog -ResolvedSelections $ResolvedSelections -ScratchDir $mountDir -ProgressCallback $ProgressCallback -PercentFrom 15 -PercentTo 18 `
                -WayOut 'Try the build again. To keep the app, build in Standard mode: a Core build always removes it.'
        }
        $appxPrefixes = Get-Tiny11CoreAppxPrefixes
        # A failed listing must stop the build: as an empty list it would remove nothing, and
        # the ISO would be reported as good.
        $appxList = Invoke-CoreDism -Arguments @('/English', "/image:$mountDir", '/Get-ProvisionedAppxPackages')
        if ($appxList.ExitCode -ne 0) { throw "dism /Get-ProvisionedAppxPackages failed (exit $($appxList.ExitCode)): $($appxList.Output)" }
        $allAppxPackages = @()
        foreach ($line in ($appxList.Output -split "`n")) {
            # D4.1 — \s*:\s* tolerates non-canonical DISM whitespace; intentional widening from upstream's literal " : ".
            if ($line -match 'PackageName\s*:\s*(.+)') { $allAppxPackages += $Matches[1].Trim() }
        }
        foreach ($pkg in $allAppxPackages) {
            foreach ($prefix in $appxPrefixes) {
                if ($pkg -like "$prefix*") {
                    $appxRemoval = Invoke-CoreDism -Arguments @('/English', "/image:$mountDir", '/Remove-ProvisionedAppxPackage', "/PackageName:$pkg")
                    # D4.3 — surface non-zero so silent removal failures are visible; build continues per upstream tolerance.
                    if ($appxRemoval.ExitCode -ne 0) {
                        Write-CoreWarning "dism /Remove-ProvisionedAppxPackage $pkg failed (exit $($appxRemoval.ExitCode)) — non-fatal, continuing"
                    }
                    break
                }
            }
        }

        # Phase 5: system-package-removal (upstream lines 130-166)
        & $ProgressCallback @{ phase='system-package-removal'; step='Removing system packages (IE, MediaPlayer, Defender, etc.)'; percent=20 }

        # DIAGNOSTIC for upcoming Phase 5b (capabilities-removal classification): dump /Get-Capabilities
        # and /Get-Features to the log so the next session can classify which artifacts should be added to
        # a 25H2-tuned strip-list. Read-only; both calls just enumerate, and Start-CoreProcess auto-logs
        # the full output via OUTPUT entries. Once Phase 5b lands with the classified strip-list, the
        # /Get-Capabilities call here becomes Phase 5b's first step (the enumeration that drives per-pattern
        # /Remove-Capability) — at that point this diagnostic block collapses into 5b naturally.
        Write-CoreLog 'DIAGNOSTIC: enumerating capabilities for Phase 5b strip-list classification'
        Invoke-CoreDism -Arguments @('/English', "/image:$mountDir", '/Get-Capabilities', '/Format:Table') | Out-Null
        Write-CoreLog 'DIAGNOSTIC: enumerating optional features for Phase 5b strip-list classification'
        Invoke-CoreDism -Arguments @('/English', "/image:$mountDir", '/Get-Features', '/Format:Table') | Out-Null

        $sysPatterns = Get-Tiny11CoreSystemPackagePatterns -LanguageCode $languageCode
        Invoke-Tiny11CoreSystemPackageRemoval -ScratchDir $mountDir -Patterns $sysPatterns

        # Phase 6: net35-enable (conditional, upstream lines 168-181)
        if ($EnableNet35) {
            & $ProgressCallback @{ phase='net35-enable'; step='Enabling .NET 3.5 from offline source'; percent=27 }
            Invoke-Tiny11CoreNet35Enable -ScratchDir $mountDir -SourcePath $sxsSourcePath -EnableNet35:$true
        }

        # Phase 7: filesystem-removal (upstream lines 182-220)
        # OOS-3 — defensive takeown+icacls before each Remove-Item; upstream relies on later WinSxS-wide takeown to clear ACLs.
        & $ProgressCallback @{ phase='filesystem-removal'; step='Removing Edge / OneDrive / WebView'; percent=32 }
        $fsTargets = Get-Tiny11CoreFilesystemTargets
        foreach ($t in $fsTargets) {
            $abs = Join-Path $mountDir $t.RelPath
            Assert-Tiny11InsideImage -ImageRoot $mountDir -Path $abs
            if (Test-Path -LiteralPath $abs) {
                # Honour $t.Recurse for takeown/icacls — upstream uses /R only on directories (lines 186-208 + 224-226),
                # not on the OneDriveSetup.exe file (lines 217-220). takeown rejects `/R` on a file with
                # "ERROR: The specified path is not a valid directory path." — pass -Recurse:$false for files.
                Remove-CoreImageItem -Path $abs -Name $t.RelPath -Recurse $t.Recurse -TakeOwnership $true
            }
        }

        # WinRE.wim — delete-then-create-empty pattern (upstream lines 212-216)
        $winreWim = Join-Path $mountDir 'Windows\System32\Recovery\winre.wim'
        Assert-Tiny11InsideImage -ImageRoot $mountDir -Path $winreWim
        if (Test-Path -LiteralPath $winreWim) {
            Remove-Tiny11FolderLink -Path $winreWim     # when the file itself is a link, only that goes
            $recoveryDir = Join-Path $mountDir 'Windows\System32\Recovery'
            # The folder and the one file, not the tree: nothing else in there is touched.
            foreach ($p in $recoveryDir, $winreWim) {
                if (-not (Test-Path -LiteralPath $p)) { continue }
                Invoke-CoreTakeown -Path $p | Out-Null
                Invoke-CoreIcacls  -Path $p | Out-Null
            }
            if (Test-Path -LiteralPath $winreWim) { Remove-Item -LiteralPath $winreWim -Force }
            New-Item -Path $winreWim -ItemType File -Force | Out-Null
        }

        # Phase 8: winsxs-wipe (longest single phase, upstream lines 222-332)
        & $ProgressCallback @{ phase='winsxs-wipe'; step='Taking ownership and wiping WinSxS (slowest phase, ~5-10 min)'; percent=35 }
        Invoke-Tiny11CoreWinSxsWipe -ScratchDir $mountDir -Architecture $architecture

        # Phase 9: registry-load (upstream lines 334-339)
        & $ProgressCallback @{ phase='registry-load'; step='Loading hives'; percent=66 }
        # The loads are inside the try: when the third one fails, the first two must go again,
        # or DISM cannot unmount the image.
        try {
            Mount-Tiny11AllHives -ScratchDir $mountDir
            $allTweaks = Get-Tiny11CoreRegistryTweaks
            $phaseMap = @{
                'bypass-sysreqs'   = @{ phase='registry-bypass';            step='Applying system-requirement bypass keys'; percent=68 }
                'sponsored-apps'   = @{ phase='registry-sponsored-apps';    step='Disabling sponsored apps + ContentDeliveryManager'; percent=71 }
                'telemetry'        = @{ phase='registry-telemetry';         step='Disabling telemetry'; percent=73 }
                'defender-disable' = @{ phase='registry-defender-disable';  step='Disabling Windows Defender services'; percent=75 }
                'update-disable'   = @{ phase='registry-update-disable';    step='Disabling Windows Update'; percent=77 }
                'ifeo-block'       = @{ phase='registry-ifeo-block';        step='Blocking WU repair binaries via IFEO Debugger redirect'; percent=78 }
                'misc'             = @{ phase='registry-misc';              step='BitLocker / Chat / Copilot / Teams / Outlook / etc.'; percent=79 }
            }
            foreach ($cat in @('bypass-sysreqs', 'sponsored-apps', 'telemetry', 'defender-disable', 'update-disable', 'ifeo-block', 'misc')) {
                & $ProgressCallback $phaseMap[$cat]
                foreach ($t in ($allTweaks | Where-Object Category -eq $cat)) { Set-CoreRegistryTweak -Tweak $t }
            }

            # A11/v1.0.3: apply user's catalog actions on top of Core's hardcoded
            # registry tweaks, while all 5 hives are still mounted. Catalog runs
            # AFTER Core's tweaks so user-customizable layer overrides Core's
            # foundation for any overlapping keys -- and so new v1.0.3 catalog
            # entries that Core doesn't know about (RotatingLockScreen*,
            # SlideshowEnabled, WindowsStore AutoDownload, plus the new
            # registry-pattern-zero action type) actually land at offline build
            # time. Pre-v1.0.3 this was missing -- Core relied entirely on the
            # post-boot cleanup task at first boot, which meant Core +
            # -NoPostBootCleanup left the catalog unapplied. Restores symmetry
            # with Worker (Tiny11.Worker.psm1's Invoke-Tiny11ApplyActions call).
            # v1.0.8 audit A7: the gate is decoupled from the runtime cleanup-
            # task install ($InstallPostBootCleanup) -- $Catalog data drives the
            # offline overlay regardless of whether a runtime task is installed.
            if ($Catalog -and $ResolvedSelections) {
                & $ProgressCallback @{ phase='registry-catalog'; step='Applying catalog tweaks (offline overlay)'; percent=80 }
                Invoke-Tiny11ApplyActions `
                    -Catalog $Catalog `
                    -ResolvedSelections $ResolvedSelections `
                    -ScratchDir $mountDir `
                    -ProgressCallback $ProgressCallback `
                    -PercentFrom 80 -PercentTo 81
            }

            # The registry half of phase 17, here because it needs the SOFTWARE hive.
            foreach ($t in Get-Tiny11CoreScheduledTaskTargets) { Remove-Tiny11OfflineTaskRegistration -RelPath $t.RelPath }
            & $ProgressCallback @{ phase='registry-unload'; step='Unloading hives'; percent=81 }
        }
        finally {
            Dismount-Tiny11AllHives
        }

        # Phase 17: scheduled-task-cleanup (upstream lines 420-438)
        # D17.1 — $mountDir is correct here; upstream's hardcoded "C:\scratchdir" only works when scratch root is C: (context-trap CT-2).
        $taskTargets = @(Get-Tiny11CoreScheduledTaskTargets)
        & $ProgressCallback @{ phase='scheduled-task-cleanup'; step="Removing $($taskTargets.Count) scheduled task definitions"; percent=82 }
        foreach ($t in $taskTargets) {
            $abs = Join-Path $mountDir "Windows\System32\Tasks\$($t.RelPath)"
            Assert-Tiny11InsideImage -ImageRoot $mountDir -Path $abs
            if (Test-Path -LiteralPath $abs) {
                Remove-CoreImageItem -Path $abs -Name "Tasks\$($t.RelPath)" -Recurse $t.Recurse -TakeOwnership $false
            }
        }

        # Phase 18: inject-postboot-cleanup (replaces upstream lines 478-480 offline /Cleanup-Image).
        # Reasoning: 25H2+ ISOs ship with CBS pre-staged Windows Update content (CU 26200.NNNN)
        # that all offline /Cleanup-Image variants reject with 0x800f0806 (CBS_E_PENDING) — the
        # CBS log diagnoses this as "Pending content found, aborting maintenance" and only
        # resolves at first boot. /RevertPendingActions only schedules the revert for next boot;
        # it can't execute offline. So we inject SetupComplete.cmd that runs the equivalent
        # /Cleanup-Image online during first-boot OOBE completion, in SYSTEM context, when CBS
        # pending state has resolved naturally. The script self-deletes after running and logs
        # to %SystemDrive%\Windows\Logs\tiny11-postboot.log.
        # Tradeoff: image ships at the offline size (~1-2 GB heavier than upstream-against-23H2)
        # and shrinks at first user boot.
        & $ProgressCallback @{ phase='inject-postboot-cleanup'; step='Installing SetupComplete.cmd for first-boot /Cleanup-Image'; percent=84 }
        # Callee keeps the PostBootCleanup-prefixed param names -- Install-Tiny11CorePostBootCleanup
        # is specifically the cleanup-install function so the names are accurate to its scope.
        # Only Invoke-Tiny11CoreBuildPipeline's signature was renamed in v1.0.8 audit A7.
        Install-Tiny11CorePostBootCleanup -MountDir $mountDir `
            -PostBootCleanupCatalog $Catalog `
            -PostBootCleanupResolvedSelections $ResolvedSelections `
            -PostBootCleanupEnabled $InstallPostBootCleanup

        # Announced here and not in the finally block, see the rule at the top.
        & $ProgressCallback @{ phase='unmount-install'; step='Unmounting install.wim with /Commit'; percent=86 }
        $pipelineSucceeded = $true
    }
    finally {
        # Phase 19: unmount-install (commit on success, discard on failure; upstream lines 482-483)
        # OOS-7 — /Discard on pipeline failure protects against committing partially-corrupt edits; upstream always /Commits.
        $unmount = Dismount-CoreImage -MountDir $mountDir -Save $pipelineSucceeded
        # The UI offers its cleanup button and commands only while mountActive is true, so the
        # marker says what DISM confirmed and not what was attempted.
        & $ProgressCallback @{ phase='mount-state'; step="install.wim: saved=$($unmount.Saved), unmounted=$($unmount.Released)"; percent=86; mountActive=(-not $unmount.Released); mountDir=$mountDir; sourceDir=$sourceDir }
        # Finally-context: a throw would replace the error that ended the build.
        if (-not $pipelineSucceeded -and $unmount.Message) { Write-CoreWarning "install.wim: $($unmount.Message)" }
    }
    if (-not $unmount.Saved) { throw "install.wim could not be saved: $($unmount.Message)" }

    # Phase 20: export-install -> install2.wim, then rename (upstream lines 484-487)
    # Phase 20 does TWO jobs at once: compresses install.wim AND narrows it to the user's
    # selected edition (multi-edition wim -> single-edition wim). Without it, Windows Setup
    # prompts the user to pick an edition at install time even though they already chose one
    # in Step 1. Upstream tiny11Coremaker conflates these because /Compress:max + per-index
    # export are the same DISM call.
    # FastBuild keeps the narrowing but swaps /Compress:max (LZX, slow) for /Compress:fast
    # (XPRESS, ~5-8x faster). The output install.wim is single-edition and modestly larger
    # than the max-compressed equivalent, but still much smaller than no-compression.
    if ($FastBuild) {
        & $ProgressCallback @{ phase='export-install-narrow'; step='Narrowing install.wim to selected edition with /Compress:fast (FastBuild)'; percent=89 }
        $installWim2 = Join-Path $sourceDir 'sources\install2.wim'
        Invoke-Tiny11CoreImageExport -SourceImageFile $installWim -DestinationImageFile $installWim2 -SourceIndex $wimIndex -Compress 'fast'
        Remove-Item -LiteralPath $installWim -Force
        Rename-Item -LiteralPath $installWim2 -NewName 'install.wim'
    } else {
        & $ProgressCallback @{ phase='export-install'; step='Exporting install.wim with /Compress:max'; percent=89 }
        $installWim2 = Join-Path $sourceDir 'sources\install2.wim'
        Invoke-Tiny11CoreImageExport -SourceImageFile $installWim -DestinationImageFile $installWim2 -SourceIndex $wimIndex -Compress 'max'
        Remove-Item -LiteralPath $installWim -Force
        Rename-Item -LiteralPath $installWim2 -NewName 'install.wim'
    }
    Remove-UnfitAnswerFile -SourceDir $sourceDir

    # Phase 21: boot-wim (upstream lines 491-523)
    # Mount boot.wim index 2, apply bypass-sysreqs subset + CmdLine extra, unmount /commit
    & $ProgressCallback @{ phase='boot-wim'; step='Mounting boot.wim index 2 + applying bypass-sysreqs'; percent=93 }
    $bootWim = Join-Path $sourceDir 'sources\boot.wim'
    Invoke-CoreTakeown -Path $bootWim | Out-Null
    Invoke-CoreIcacls  -Path $bootWim | Out-Null
    # D21.2 — -EA SilentlyContinue: takeown+icacls usually clears RO already; tolerate residual case (upstream halts here without try/catch).
    Set-ItemProperty -LiteralPath $bootWim -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
    $bootMountResult = Invoke-CoreDism -Arguments @('/English', '/Mount-Image', "/ImageFile:$bootWim", '/Index:2', "/MountDir:$mountDir")
    if ($bootMountResult.ExitCode -ne 0) {
        throw "DISM /Mount-Image (boot.wim index 2) failed (exit $($bootMountResult.ExitCode)): $($bootMountResult.Output)"
    }
    $bootSucceeded = $false
    try {
        # Brief second mount window (boot.wim) — cleanup applies to same $mountDir path.
        & $ProgressCallback @{ phase='mount-state'; step="boot.wim mounted at $mountDir"; percent=93; mountActive=$true; mountDir=$mountDir; sourceDir=$sourceDir }
        try {
            Mount-Tiny11AllHives -ScratchDir $mountDir
            # Apply only the bypass-sysreqs subset to the setup image
            foreach ($t in (Get-Tiny11CoreRegistryTweaks | Where-Object Category -eq 'bypass-sysreqs')) { Set-CoreRegistryTweak -Tweak $t }
            # Plus the setup-image-only CmdLine override (upstream tiny11Coremaker.ps1 line 514)
            Set-CoreRegistryTweak -Tweak ([pscustomobject]@{ Op='add'; Hive='zSYSTEM'; Path='Setup'; Name='CmdLine'; Type='REG_SZ'; Value='X:\sources\setup.exe' })
        }
        finally {
            Dismount-Tiny11AllHives
        }
        $bootSucceeded = $true
    }
    finally {
        # Same rules as for install.wim: commit only a complete image, report only what DISM
        # confirmed. A boot.wim without the bypass keys would stop Setup with "This PC can't
        # run Windows 11" on the PCs the bypass exists for.
        $unmount = Dismount-CoreImage -MountDir $mountDir -Save $bootSucceeded
        & $ProgressCallback @{ phase='mount-state'; step="boot.wim: saved=$($unmount.Saved), unmounted=$($unmount.Released)"; percent=94; mountActive=(-not $unmount.Released); mountDir=$mountDir; sourceDir=$sourceDir }
        if (-not $bootSucceeded -and $unmount.Message) { Write-CoreWarning "boot.wim: $($unmount.Message)" }
    }
    if (-not $unmount.Saved) { throw "boot.wim could not be saved: $($unmount.Message)" }
    Assert-Tiny11WimIntegrity -ImagePath $bootWim -Index 2

    # Phase 22: export-install-esd with /Compress:recovery, then delete install.wim (upstream lines 525-527)
    # FastBuild skips this; install.wim ships as-is and Windows Setup picks it up directly
    # (no .esd is needed — setup.exe accepts either install.wim or install.esd in \sources\).
    if ($FastBuild) {
        & $ProgressCallback @{ phase='export-install-esd-skip'; step='Skipping /Compress:recovery esd export (FastBuild)'; percent=96 }
        $shippedImage = $installWim
    } else {
        & $ProgressCallback @{ phase='export-install-esd'; step='Exporting install.esd with /Compress:recovery'; percent=96 }
        # After phase 20 rename, install.wim is the exported/compressed one
        $installWimFinal = Join-Path $sourceDir 'sources\install.wim'
        $installEsd = Join-Path $sourceDir 'sources\install.esd'
        Invoke-Tiny11CoreImageExport -SourceImageFile $installWimFinal -DestinationImageFile $installEsd -SourceIndex 1 -Compress 'recovery'
        Remove-Item -LiteralPath $installWimFinal -Force
        $shippedImage = $installEsd
    }
    Assert-Tiny11WimIntegrity -ImagePath $shippedImage -Index 1

    # Phase 23: iso-create (upstream lines 529-559)
    # Both steps are Tiny11.Worker's: Resolve-Tiny11Oscdimg finds oscdimg.exe, and
    # Invoke-Tiny11Oscdimg writes the ISO and throws when that fails. Resolved a second time
    # (see preflight), which checks the file again right before it runs as administrator.
    & $ProgressCallback @{ phase='iso-create'; step='Creating bootable ISO with oscdimg'; percent=98 }
    $oscdimg = Resolve-Tiny11Oscdimg -CacheDir $oscdimgCacheDir
    # D23.2 — $sourceDir resolves to upstream's "$ScratchDisk\tiny11" structurally (Phase 1 Copy-Item mirrors upstream line 61 layout).
    Invoke-Tiny11Oscdimg -OscdimgPath $oscdimg -SourceDir $sourceDir -OutputPath $OutputIso

    & $ProgressCallback @{ phase='complete'; step='Build complete'; percent=100; outputPath=$OutputIso }
}

Export-ModuleMember -Function `
    Set-Tiny11CoreLogPath, `
    Write-CoreLog, `
    Get-Tiny11CoreAppxPrefixes, `
    Get-Tiny11CoreLanguageCodeFromDismIntl, `
    Get-Tiny11CoreSystemPackagePatterns, `
    Get-Tiny11CoreFilesystemTargets, `
    Get-Tiny11CoreScheduledTaskTargets, `
    Get-Tiny11CoreWinSxsKeepList, `
    Get-Tiny11CoreRegistryTweaks, `
    New-Tiny11CorePostBootCleanupScript, `
    New-Tiny11CoreWuEnforceScript, `
    New-Tiny11CoreWuEnforceTaskXml, `
    Install-Tiny11CorePostBootCleanup, `
    Invoke-Tiny11CoreSystemPackageRemoval, `
    Invoke-Tiny11CoreNet35Enable, `
    Invoke-Tiny11CoreImageExport, `
    Invoke-Tiny11CoreWinSxsWipe, `
    Invoke-Tiny11CoreBuildPipeline
