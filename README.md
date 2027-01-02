<p align="center">
  <img src="launcher/Resources/tiny11options.png" alt="tiny11options" width="512">
</p>

# tiny11options

> **Built on the shoulders of [ntdevlabs / NTDEV](https://github.com/ntdevlabs) and the upstream [tiny11builder](https://github.com/ntdevlabs/tiny11builder) project.** Enormous credit to the upstream maintainer for the years of deep image-trimming work that this fork stands on — the DISM orchestration, the `install.wim` + `boot.wim` mount/commit choreography, the autounattend integration, the scratch-mount-deploy pipeline. tiny11options exists only because that foundation was built first. If you find this fork useful, please go give the original a star and consider donating to them for this incredible project!

A catalog-driven Windows 11 image trimmer with an interactive WebView2 + WPF wizard. Build your own customized Win11 ISO by picking what to keep and what to remove from a curated list of 75 items across 10 categories.

## What's different from upstream

| | Upstream tiny11builder | tiny11options |
|---|---|---|
| Removal list | Fixed | You choose, item-by-item, via wizard or JSON profile |
| Interface | Linear PS script | 3-step WebView2 + WPF wizard, OR scripted via `-Source` / `-Config` |
| Catalog | Hardcoded in script | Single source of truth in `catalog/catalog.json` |
| Re-running with same selections | Re-edit script | `-Config <profile>.json` |
| Edge removal | Yes | Yes — but WebView2 Runtime is **explicitly preserved** (see below) |

## Two ways to run it

| | What it needs | Use when |
|---|---|---|
| **`tiny11options.exe`** (the app) | Nothing — single Win32 binary, downloaded from [Releases](https://github.com/bilbospocketses/tiny11options/releases) | You want the wizard, or a scripted build without cloning anything |
| **`tiny11maker.ps1`** (command line only, from a repo clone) | Windows PowerShell 5.1 (built into every Windows install) — OR PowerShell 7+ (`pwsh.exe`, [must be installed separately](https://github.com/PowerShell/PowerShell/releases)) | You've cloned the repo to fork / customize / iterate; you're running CI without distributing the launcher binary; your PC is arm64 |

The wizard is in `tiny11options.exe` only. `tiny11maker.ps1` opens no window: started without a source or an edition, it names what is missing, points you to the app and exits with 1. Scripted builds work with both, and the examples below show them side by side.

### Interactive (GUI wizard)

A 1200×900 wizard window opens (resizable; size remembered between sessions in `%LOCALAPPDATA%\tiny11options-data\settings.json`). The theme follows your system light/dark preference on first launch, with a toggle button in the header to override (override is persisted in WebView2 localStorage):

1. **Source** — two-column layout. **Left card (Source & paths)** carries four required fields marked with a red asterisk: Win11 ISO source, edition, scratch directory, output ISO path. Scratch is prefilled with a new folder under `%LOCALAPPDATA%\tiny11options-scratch`, and output with `tiny11.iso` in `<Documents>\tiny11_outputs`; you can replace both. With a scratch folder of your own, the ISO is suggested beside it. Path fields validate format + parent-exists + writability before letting you advance. A right-aligned "Fields marked with * are required" legend sits in the card header. **Right card (Build options)** carries five toggles: unmount source ISO when finished, fast-build (skip recovery compression), install post-boot cleanup task (default on), log build output (default on; expands an indented "Append to existing log" sub-toggle that preserves prior log entries instead of overwriting), and Core mode (checking it expands a drawer with the Core-mode warning + a ".NET 3.5" sub-option; Core mode skips Step 2 entirely).
2. **Customize** — browse 10 categories of removable items + tweaks; drill into any category to fine-tune; click anywhere on a row to toggle it; "Check all" / "Uncheck all" button operates on the visible filtered set; Save / Load profile JSON; cross-category search.
3. **Build** — read-only four-card confirmation: **Paths**, **Build mode**, **Customizations**, and a fourth "Ready to build" CTA card. Its Build ISO button stays disabled while the output path is being checked or has an error. The first three carry per-card "Edit in Step X" buttons that jump back and focus the relevant field; on Customizations only for a Standard build, because Core has no Step 2. The fourth card transforms in place when you click Build: progress bar + phase + step + cancel buttons during the build, with an expandable "Show build details" panel; completion + error + cancel surfaces also reuse the fourth card while the first three stay frozen at click-time values. The wizard breadcrumb at the top is clickable for both forward and backward navigation (forward gated by the same required-fields check as the Next button; all navigation is disabled mid-build).

Double-click the Start menu shortcut after running the Velopack `Setup.exe` from [Releases](https://github.com/bilbospocketses/tiny11options/releases), or launch directly from any terminal (`cmd.exe`, `powershell.exe`, or `pwsh.exe` — all work):

```powershell
.\tiny11options.exe
```

### Scripted (CLI / headless)

Pass `-NonInteractive` and the build args (the same things you'd otherwise click through in the wizard) to either one. All forms below produce identical builds. One default differs from the wizard: there, "Fast build" is checked; a scripted build does it only with `-FastBuild`.

**Run them from an elevated terminal** ("Run as administrator"). The build needs administrator rights, and `tiny11maker.ps1 -NonInteractive` stops with an error when it does not have them.

**Easiest — bundled launcher (`tiny11options.exe`):**

```powershell
.\tiny11options.exe -NonInteractive `
    -Source "C:\path\to\Win11.iso" `
    -Edition "Windows 11 Pro" `
    -OutputPath "C:\out\tiny11.iso"
```

Without `-Config` the build applies every catalog item, the same as `tiny11-classic.json`. To keep some, add `-Config` with the path of a profile: one you saved in the wizard, or one of the [examples](config/examples/), which are in this repo and not in the installed app. A profile that names an item the catalog does not have is refused, with the unknown IDs in the message.

Relative paths are read from the folder you run the command in. The launcher adds `-NonInteractive` when you leave it out and passes the other arguments on to `tiny11maker.ps1`; internally it always invokes Windows PowerShell 5.1, so it's immune to the pwsh-from-pwsh constraint that affects the direct-script path below. `tiny11options.exe` also supports two launcher-only flags for build logging (`--log` / `--append`) — see [Build logging](#build-logging-launcher-only-v103) below.

**From source (`tiny11maker.ps1`):** four working forms — all produce identical builds, copy-paste safely into `cmd.exe`, `powershell.exe`, or `pwsh.exe`. **Pick whichever feels least ugly. The ONLY invocation that doesn't work is bare `pwsh -File tiny11maker.ps1` typed into a `pwsh.exe` terminal** (the rejected pwsh-from-pwsh pattern; see the red example at the bottom of this section).

#### Using Windows PowerShell 5.1 (works on every Windows — no extra install required)

Direct invocation. `-ExecutionPolicy Bypass` applies to this one command; without it, Windows 11 refuses to run any script file, because its default policy is `Restricted`:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tiny11maker.ps1 -Source "C:\path\to\Win11.iso" -Config "config\examples\tiny11-classic.json" -Edition "Windows 11 Pro" -OutputPath "C:\out\tiny11.iso" -NonInteractive
```

Equivalent with an explicit `cmd /c` wrapper:

```bat
cmd /c powershell -NoProfile -ExecutionPolicy Bypass -File tiny11maker.ps1 -Source "C:\path\to\Win11.iso" -Config "config\examples\tiny11-classic.json" -Edition "Windows 11 Pro" -OutputPath "C:\out\tiny11.iso" -NonInteractive
```

#### Using PowerShell 7+ (`pwsh.exe` must be installed first)

If you haven't installed PowerShell 7+ yet, use the Windows PowerShell 5.1 forms above instead — they work on a stock Windows install with no extra download. The forms below only work AFTER you've installed `pwsh.exe` (`winget install Microsoft.PowerShell`, the Microsoft Store, or the [GitHub releases page](https://github.com/PowerShell/PowerShell/releases)). Both forms route through a non-pwsh parent process (`cmd.exe` or `powershell.exe`) so the script's pwsh-from-pwsh gate stays quiet regardless of where you started:

```bat
cmd /c pwsh -NoProfile -ExecutionPolicy Bypass -File tiny11maker.ps1 -Source "C:\path\to\Win11.iso" -Config "config\examples\tiny11-classic.json" -Edition "Windows 11 Pro" -OutputPath "C:\out\tiny11.iso" -NonInteractive
```

```powershell
powershell -NoProfile -Command "pwsh -NoProfile -ExecutionPolicy Bypass -File tiny11maker.ps1 -Source 'C:\path\to\Win11.iso' -Config 'config\examples\tiny11-classic.json' -Edition 'Windows 11 Pro' -OutputPath 'C:\out\tiny11.iso' -NonInteractive"
```

#### The only invocation that DOESN'T work

Bare `pwsh -File tiny11maker.ps1` pasted directly into a `pwsh.exe` terminal (PowerShell 7+). The script rejects this at startup with exit code 1 because the pwsh-from-pwsh pattern deterministically produces ISOs that fail Win11 25H2 Setup product-key validation:

```diff
- # bare pwsh -File ... pasted into a pwsh terminal (PowerShell 7+):
- pwsh -NoProfile -File tiny11maker.ps1 -Source "C:\path\to\Win11.iso" -NonInteractive
-
- # Write-Error: pwsh-from-pwsh invocation is not supported. This combination has produced
- # ISOs that fail Setup product-key validation on Windows 11 25H2 (mechanism unknown;
- # build output is content-identical to working invocations).
- # Workarounds:
- #   1. Use tiny11options.exe -NonInteractive (bundled launcher, immune to this constraint and doesn't need pwsh installed).
- #   2. Use one of the powershell -File forms above (no pwsh needed at all).
- #   3. Prefix with cmd /c (the cmd /c pwsh form above).
- #   4. Wrap in powershell -Command (the powershell -Command pwsh form above).
- # exit 1
```

See [Known caveat — pwsh-from-pwsh invocation](#known-caveat--pwsh-from-pwsh-invocation) below for the full mechanism story.

#### Args reference (both)

These are the wrapper-script arguments — accepted by both `tiny11options.exe -NonInteractive ...` and `tiny11maker.ps1` direct invocations. The launcher passes them on to the script, after making the paths absolute and filling in the scratch and output paths you left out.

- **`-Source`** — accepts an `.iso` path or a drive letter (`E:`, `E:\`, just `E`). An `.iso` inside one of the build's work folders is refused.
- **`-Edition`** — resolves an edition name (case-insensitive exact match) to the right `ImageIndex` by enumerating the source. Cleaner than `-ImageIndex` because the index varies between ISOs.
- **`-ImageIndex`** — the edition index inside `install.wim` (typically 6 for Pro on consumer ISOs). Mutually exclusive with `-Edition`; use whichever you prefer. An index the source does not have is refused before the copy, with the list of editions.
- **`-Config`** — one of the example profiles in `config/examples/` or your own JSON. Unknown item IDs are refused.
- **`-ScratchDir`** — working directory the build pipeline uses for scratch space (DISM mount root, hive temp files, intermediate WIM exports). **Needs about 15 GB free, or more**; the build checks free space only on the output drive, and only when it replaces an existing ISO (see `-OutputPath`). Optional. **When invoking `tiny11maker.ps1` directly:** defaults to the script's own directory (`$PSScriptRoot`) — i.e. your repo clone, which usually isn't where you want a multi-GB write. Specify a `-ScratchDir <path>` explicitly to control where it lands. **When invoking via `tiny11options.exe`:** the default is a new folder, `%LOCALAPPDATA%\tiny11options-scratch\tiny11-<hex>`, in the wizard and in a headless run. The build works in folders of its own inside the scratch folder (see [Canceling and cleaning up](#canceling-and-cleaning-up)).
- **`-OutputPath`** — output ISO path. Optional. **When invoking `tiny11maker.ps1` directly:** defaults to `<scratchDir>\tiny11.iso` (script-internal fallback). **When invoking via `tiny11options.exe`:** the default is `<Documents>\tiny11_outputs\tiny11.iso`, in the wizard and in a headless run (the wizard names it `tiny11core.iso` in Core mode). With a scratch folder of your own, the wizard suggests the ISO beside that folder, and a headless run writes `tiny11.iso` into it. A build from the command line creates a missing output folder; the wizard creates only `<Documents>\tiny11_outputs` and refuses any other that is missing. An existing ISO of that name stays until the new one is finished, and is then replaced. That needs free space of about the size of the source, or twice that when the scratch folder is on the same drive; with less, the build stops before it copies or deletes anything. A path inside one of the build's work folders is refused, and so is the source ISO itself.
- **`-NonInteractive`** — a scripted build: the script never asks for administrator rights, and stops with an error when it does not have them. `tiny11options.exe` adds it to every headless run. Without it, `tiny11maker.ps1` restarts itself as administrator, in a new window.
- **`-FastBuild`** — skip the post-build recovery-image compression pass (about 25–40 minutes faster; the ISO is about 2 GB larger). It changes only the edition you choose: every other edition in the ISO keeps all its apps. Without it, the ISO holds only that edition.
- **`-NoPostBootCleanup`** — opt out of installing the [post-boot cleanup task](#post-boot-cleanup-task-v101). Default behavior installs the task; this switch suppresses it. Without the task, what Windows adds later stays, telemetry tasks that it adds again included (see [What the task does that the build cannot](#what-the-task-does-that-the-build-cannot)). In a Core build the switch leaves out only this task: `Keep WU Disabled`, Core's own task, which removes the update tasks again, is [always installed](#tiny11-core-smaller-non-serviceable).

The authoritative reference is the script itself:

```powershell
powershell -NoProfile -Command "Get-Help .\tiny11maker.ps1 -Detailed"
```

#### Build logging (launcher-only, v1.0.3+)

Two flags consumed by `tiny11options.exe` itself, NOT forwarded to `tiny11maker.ps1`. **They only work via the bundled launcher** — `powershell -File tiny11maker.ps1 --log ...` would just pass `--log` through to the wrapper script as an unknown parameter and fail.

- **`--log <path>`** — write build output (stdout + stderr) to the given file IN ADDITION to the attached console. Lowercase only (`--Log` / `--LOG` are NOT recognized and fall through to `tiny11maker.ps1` as unknown wrapper params).

  Two accepted forms:
  - **Space form: `--log <path>`** — the path MUST be the very next argument after `--log`. The parser greedily consumes whatever follows `--log` as the path, so do NOT put any other flag in between. Correct: `--log "C:\logs\build.log" -Source ...`. Wrong: `--log -Source ... "C:\logs\build.log"` (the parser would treat `-Source` as the log path).
  - **Equals form: `--log=<path>`** — the path is fused into the same token, no separating space. Correct: `--log="C:\logs\build.log"` or `--log=C:\logs\build.log` (no quotes needed if the path has no spaces).

  **Position of the `--log <path>` pair (or `--log=<path>` token) in the overall arg list does NOT matter** — it can sit at the start, in the middle, or at the end. Surrounding `-Source` / `-Edition` / etc. wrapper args keep their relative order after the launcher strips out the `--log` flag and its value.

  Relative paths resolve against the current working directory (the directory you ran the launcher from, captured BEFORE the launcher swaps its own `WorkingDirectory` during init). On duplicate `--log` occurrences the LAST one wins. An empty `--log=` (equals with no value) is a parse error (exit 12); a bare `--log` at the very end of the arg list with nothing after it is also a parse error (exit 12).

- **`--append`** — when paired with `--log`, append to the existing log file rather than overwriting (default is overwrite). Lowercase only.

  **Position-independent**: `--append` can appear ANYWHERE in your argument list — before `--log`, after `--log`, sandwiched between wrapper params, at the very end — it just needs `--log` to also be present somewhere on the same line. Using `--append` without `--log` is a parse error (exit 12 — "you can't append to nothing").

A headless build prints its output and errors to the terminal you started it from. Started from a program without a console, it opens a console of its own. For a file, pass `--log`; without it, nothing is saved. The Step 1 GUI checkbox ("Log build output", on by default) does NOT carry over to headless invocations; the two paths are independent. With that box checked, the wizard writes `tiny11build.log` in the scratch folder. When a build fails, the "Build failed" card shows the path of its log; for Core, that is usually Core's own `tiny11-core-build.log`, in the same folder. The cleanup leaves both logs there.

Example with `--log`:

```powershell
.\tiny11options.exe -NonInteractive --log C:\logs\tiny11build.log `
    -Source "C:\path\to\Win11.iso" `
    -Edition "Windows 11 Pro" `
    -OutputPath "C:\out\tiny11.iso"
```

#### Exit codes

`tiny11options.exe` is a windowed program, so a terminal does not wait for it and the prompt comes back while the build runs. To wait for the build and read its exit code, start it like this:

```powershell
$build = Start-Process .\tiny11options.exe -Wait -PassThru -ArgumentList '-NonInteractive -Source "C:\path\to\Win11.iso" -Edition "Windows 11 Pro" -OutputPath "C:\out\tiny11.iso"'
$build.ExitCode
```

Ctrl+C in that terminal cancels the build and cleans up. With `-Wait`, a second Ctrl+C may not reach the app; if nothing happens, close the terminal instead. Closing the terminal ends the build too, but without a cleanup: see [Canceling and cleaning up](#canceling-and-cleaning-up).

| Code | Meaning |
|---|---|
| `0` | success |
| `1` | build failure, or an unexpected error; the message says what happened |
| `2` | host-architecture rejection (non-x64 host — see [Architecture and language support](#architecture-and-language-support)) |
| `10` | resource-extraction failure |
| `11` | Windows PowerShell could not be started; the message names its full path and the reason |
| `12` | invalid `--log` / `--append` argument |
| `13` | log file could not be opened |
| `14` | build canceled with Ctrl+C, whatever became of the cleanup; the output and the log say what is left |

`tiny11maker.ps1` (direct invocation): `0` for success, `1` for everything else: a failed build, a missing `-Source` or edition, or the pwsh-from-pwsh gate (see the red example above).

## Post-boot cleanup task (v1.0.1+)

Windows cumulative updates silently restage inbox apps (Clipchamp, Copilot, Outlook, etc.) and reset hardening registry values. Microsoft confirms this is by design ([Q&A 4081909](https://learn.microsoft.com/en-us/answers/questions/4081909/windows-11-cumulative-update-changing-registry-com): *"Windows Update restores registry settings. This is by design."*).

The post-boot cleanup task re-removes only the items you chose to remove at build time, every time Windows Update finishes installing an update (plus daily at 03:00, 10 minutes after every boot and 1 minute after every sign-in, as a backstop).

The task:

- Is **tailored per build** -- your selections at Step 2 of the launcher determine exactly what gets re-removed. Items you chose to keep are never touched.
- Is **idempotent** -- already-correct state is a fast read-and-skip; only restaged items get the work done. Logged to `C:\Windows\Logs\tiny11-cleanup.log` (two files of 5000 lines, about the last 25 to 50 runs: one to three weeks for most PCs). In the same folder, the script that sets up the task writes `tiny11-cleanup-setup.log` (`tiny11-postboot.log` in Core), and Core's `Keep WU Disabled` task writes `tiny11-wu-enforce.log`.
- Runs as **SYSTEM** at boot, at sign-in, daily and on every WU EventID 19. Default execution time limit 30 minutes. One run at a time; a run that could not do something says `FAILED` in the log and ends with result `0x1` in Task Scheduler. An emptied folder that is still in use is no failure.
- Corrects per-user settings only for **signed-in users** and for profiles created later. A signed-out user is corrected at their next sign-in, which is why the task also runs then.
- Is **opt-out**. Uncheck "Install post-boot cleanup task" in Step 1 of the launcher, or pass `-NoPostBootCleanup` on the CLI. In Core mode, `Keep WU Disabled` is a second task, and it is [installed either way](#tiny11-core-smaller-non-serviceable).

**`tweak-disable-sponsored-apps` does more than stop sponsored apps.** It is on by default, and the cleanup task applies it again for as long as Windows is installed. It also:

- **stops automatic updates of all Microsoft Store apps**, the ones you keep or install later included. Update them yourself in the Store;
- **stops Windows Update from bringing the monthly malware removal tool** (Windows Malicious Software Removal Tool);
- **stops apps from being sent to the PC** from the Microsoft Store on the web or another device;
- **turns off Windows Spotlight, the lock screen slideshow and the default Start pins;**
- **turns off content from Microsoft's cloud in Windows features**, which show their default content instead.

If you want any of these, uncheck the item in Step 2. That also brings back the sponsored apps and suggestions. A Core build has no Step 2 and always applies the item.

**Sponsored-app coverage (catalog-complete since v1.0.3).** The `tweak-disable-sponsored-apps` item disables the full `ContentDeliveryManager` value set (sponsored content, Start-pin suggestions, lock-screen rotation/slideshow, feature management, consumer features) plus the `HKLM\SOFTWARE\Policies\Microsoft\WindowsStore\AutoDownload=2` policy ("Turn off Automatic Download and Install of updates"), and zeroes any residual `SubscribedContent-*Enabled` values via a pattern-zero pass. These per-user values propagate to profiles created after cleanup runs (the task loads `C:\Users\Default\NTUSER.DAT` into a transient `HKU:\tiny11_default` mount, writes through it, and unloads -- new accounts inherit the disabled state).

### What the task does that the build cannot

The build changes the Windows image; it cannot stop Windows from adding things after the installation. The five telemetry items that remove scheduled tasks are an example: the build deletes those tasks from the image, with the cleanup task on or off, but Windows can add such tasks again by itself. Only the post-boot cleanup task removes those, so with `-NoPostBootCleanup` they stay.

### When the task gets set up

Windows Setup runs the script that registers the task (`C:\Windows\Setup\Scripts\SetupComplete.cmd`) at the end of the installation. **On a PC with a Windows product key in its firmware, as laptops and brand-name PCs usually have, Windows skips that script** (except on Enterprise editions). There the ISO starts it at the **first sign-in** instead: a console window may open, and the desktop can take a few minutes longer to appear, once. The first account created during setup is an administrator, which this needs. If the first person to sign in is not an administrator, Windows asks for one; after Cancel, the task is not registered.

This covers both build modes. In Core it is also what registers the task that keeps Windows Update disabled. If the source image already had a `SetupComplete.cmd`, it is kept as `SetupComplete.orig.cmd` and runs first.

To check a PC: `Get-ScheduledTask -TaskPath '\tiny11options\'` in an elevated PowerShell should list `Post-Boot Cleanup` (and `Keep WU Disabled` for Core).

### Choose carefully -- build-time selections are permanent for the life of this ISO

The cleanup task carries the contract in BOTH directions:

- **Items you chose to KEEP at build time will always stay.** If you kept Edge, the cleanup task literally contains no Edge-removal code -- it's not a runtime "should I skip this?" check, the relevant commands are simply not in the generated `C:\Windows\Setup\Scripts\tiny11-cleanup.ps1`. Microsoft can restage Edge through every CU it wants; the task will never touch it.

- **Items you chose to REMOVE at build time will keep getting removed -- forever.** If you removed Clipchamp at build time and later change your mind and install it from the Store, the cleanup task will detect it and remove it again at the next trigger (every boot, every sign-in, daily at 03:00, and on every Windows Update EventID 19). There is no "pause for this user", no "ignore once", no opt-out at runtime.

**Plan your selections with long-term use in mind.** The cleanup task makes your decisions stick -- that's the whole point of v1.0.1 -- but it also means you need to choose at build time as if your selections are baked into the OS, because they effectively are.

**Changing your mind later means a full reinstall.** If 6 months in you decide you actually want an app you removed, the only path back is:

1. Build a fresh ISO with the updated selections (or import your prior `.json` profile in Step 2 and tweak it).
2. Reinstall Windows from the new ISO.
3. Reinstall your applications, restore your data, redo your customizations.
4. You *could* delete the prebuilt task in Task Scheduler, but this would allow all of the other apps that you don't want back in as well. 

The cleanup task on an already-deployed system cannot be reconfigured at runtime -- its decision tree is baked into the script at build time and stays that way for the life of the ISO.

**Practical tip:** if you're on the fence about an app, keep it. The marginal cost of keeping an app is ~50-100 MB on disk; the cost of being wrong is a full Windows reinstall. Errors of "I removed too much" are far more expensive than errors of "I kept too much".

## Build modes

The launcher offers two build modes in Step 1. Pick the one that fits your use case:

### Standard tiny11 (default)

Reduced Windows 11 image. Removes ~75 catalog items (consumer apps, Office stubs, telemetry components, sponsored apps, scheduled tasks, etc.) configurable per-item in Step 2. Output ISO is ~2 GB smaller than vanilla Windows 11; with the "Fast build" checkbox unchecked, recovery compression saves an additional ~2 GB.

**Use when:** you want a leaner Windows 11 install for everyday use, kept up to date via Windows Update, with the option to add languages or enable features later. Suitable as a daily-driver Windows install.

**Serviceability:** ✅ Windows Update works. Languages and features can be added post-install. Standard Microsoft servicing pipeline applies.

### tiny11 Core (smaller, non-serviceable)

Significantly more aggressive image reduction. In addition to standard tiny11's removals, Core also:
- Removes the entire WinSxS component store (preserving only ~30 retained subdirs needed for boot)
- Disables Windows Defender (services set to disabled)
- Disables Windows Update (services + policies + RunOnce)
- Keeps it disabled with a scheduled task of its own, `Keep WU Disabled`. **The task runs every minute as SYSTEM for as long as Windows is installed, and it is installed even when you turn the post-boot cleanup task off.** It disables the update services again, removes the update tasks again and ends update programs that are running
- Blocks 13 programs that belong to updating, such as `UsoClient.exe`, `SihClient.exe` and `UpdateAssistant.exe`: Windows starts `systray.exe` in their place
- Hides the Windows Update and Windows Security pages in Settings
- Removes `Windows\System32\Microsoft-Edge-Webview`, as `remove-edge-webview` does in a Standard build (see [WebView2 boundary](#webview2-boundary))
- Removes additional system packages: Internet Explorer remnants, Media Player, WordPad, TabletPCMath, StepsRecorder, language features (Handwriting/OCR/Speech/TextToSpeech), Wallpaper-Content-Extended, Defender-Client, Kernel-LA57 (5-level paging; x64 images only)
- Replaces winre.wim with an empty file
- Optionally enables .NET 3.5 at build time (the only feature you can opt into — cannot be added post-install)

**Use when:** rapid VM testing, short-lived dev environments, embedded/appliance scenarios where post-install changes don't matter and the smallest practical Windows 11 image is the goal.

**Serviceability:** ❌ Windows Update is disabled and the WinSxS store is gone. You cannot install Windows Updates, add languages, or enable Windows features after install. **Not suitable as a daily-driver Windows install.**

**Build time:** Core builds take ~30-45 minutes with default compression. The WinSxS-wipe phase alone runs ~5-10 minutes — longer than any single phase in a standard build. **Fast Build** (checkbox in Step 1) skips Phase 22's recovery compression and swaps Phase 20's `/Compress:max` for `/Compress:fast`, saving roughly 15-30 minutes per Core build at the cost of a modestly larger ISO. Recommended for VM testing and iterative builds where ISO size doesn't matter.

To select Core mode, check the "Build tiny11 Core" box at the bottom of Step 1. The wizard then skips Step 2 (no per-item customization in Core) and goes directly to Step 3 with a Core-mode summary.

### One build at a time

A PC can run one build at a time, whichever way it was started: a second one stops at once with "Another tiny11options build is already running on this PC". The registry of the image is loaded under fixed names, so two builds would damage each other. The cleanup uses the same lock. The app also does not install an update while a build or a cleanup runs.

### Canceling and cleaning up

**The build's own folders.** A Standard build works in `tiny11` and `scratchdir` inside the scratch folder, a Core build in `source` and `mount`. Beside each one it puts a marker file, for example `source.tiny11`. The build and the cleanup delete only folders with a marker. If the scratch folder already has a folder of that name with files in it and no marker, the build stops before it writes anything: choose another scratch folder.

**Canceling in the wizard.** "Cancel build" stops the build and everything it started. "Cancel build & clean up" also deletes the work folders, and first discards the Windows image if one is mounted. Both work from the start of the build; if nothing has been copied yet, there is nothing to delete, and the second one only cancels. After a plain cancel or a failed build that left work folders behind, the same cleanup is offered as "Run cleanup automatically", with the commands to do it by hand below it. Those commands change nothing while a build or another cleanup runs, and nothing in a folder that the app did not create.

If you skip the cleanup, the files stay, often several GB. The next build with the same scratch folder clears them, but the app suggests a new scratch folder each time it starts. The Windows image can also stay mounted, and registry hives of it can stay loaded on your PC. The next build unloads the hives, whatever its scratch folder is, and so does a restart.

**A file such as `tiny11.iso.partial` in the output folder** can be one of two things. A build that is canceled or ended while it writes the ISO can leave an incomplete one, which you can delete. When a new ISO is complete but cannot get its name, for example because another program has the earlier ISO open, the build fails, keeps the new ISO under this name and says so: rename it by hand. No cleanup deletes the file, but the next build to the same output path does.

**Closing the window during a build** asks first. "Yes" cancels the build, deletes any work folders it left, as above, and closes. If that fails, the window stays open and shows why. If the build could not be stopped, close the window once more: the app then ends without a cleanup, and Windows ends the build with it. If the app itself is ended from outside, Windows ends the build with it, without a cleanup.

**Canceling a headless build.** Ctrl+C ends the build with everything it started, deletes its work folders as above, and unmounts the source ISO. This can take a few minutes, and there is no time limit. A second Ctrl+C leaves at once. So does closing the terminal, with the same result, but then nothing more is shown or written to the log:

- While the build is being stopped: Windows ends what is left of it. Nothing is cleaned up.
- During the cleanup: it goes on by itself, without showing anything. The source ISO can stay mounted.
- During the unmount: it goes on by itself. If it fails, the source ISO stays mounted.

**If another build or cleanup is running on this PC,** the source ISO stays mounted after a cancel or a failed build, because the other build may be copying from it. A headless build says so when it leaves the ISO mounted.

**Closing the terminal of a headless build** ends the build at once, without a cleanup. It can leave the work folders `tiny11` and `scratchdir` (several GB), a Windows image mounted in `scratchdir`, registry hives of that image loaded on your PC, and the source ISO mounted. The next build with the same `-ScratchDir` clears all of this except the ISO. To clean up without another build, run this in an elevated terminal. `<version>` is the newest folder there; without `-ScratchDir`, the scratch folder is the newest `tiny11-<hex>` folder in `%LOCALAPPDATA%\tiny11options-scratch`:

```powershell
powershell -ExecutionPolicy Bypass -File "C:\ProgramData\tiny11options\resources\<version>\tiny11-cancel-cleanup.ps1" `
    -MountDir "<scratch folder>\scratchdir" -SourceDir "<scratch folder>\tiny11"
```

To unmount the ISO, right-click its drive in File Explorer and choose Eject.

**When the cleanup stops with "REBOOT REQUIRED"**, Windows still holds the image. Restart the PC, then build again with the same scratch folder: the build discards the old image first.

**After a finished build**, the Build complete card shows "Clean up scratch directory" if work folders are left. A Core build leaves them, several GB; a Standard build deletes its own, so the button appears only when that failed. The finished ISO is safe, because the cleanup refuses to run when the ISO is inside a folder it would delete.

**Folders left by version 1.0.31 or older** have no marker, so nothing deletes them for you. Delete them yourself, but look into `scratchdir` or `mount` first. If it is not empty, an image may still be mounted there: restart the PC, run `dism /Unmount-Image /MountDir:"<that folder>" /Discard` in an elevated terminal, and delete both folders when it is empty. The older suggested scratch folders are in `<Documents>\tiny11_outputs`, next to your finished ISOs.

**Uninstalling the app** leaves three folders behind: `%LOCALAPPDATA%\tiny11options-data`, with the window size, the theme and the place of your last profile; `%LOCALAPPDATA%\tiny11options-scratch`, with the suggested scratch folders; and `%ProgramData%\tiny11options`, with the scripts the app runs, which only an administrator can delete. You can delete all three when neither the app nor a build is running. Up to version 1.0.32 the settings are deleted with the app, so the first folder is not there; version 1.0.31 and older had none of the three. If a build still has something to clean up, do that before you uninstall.

## WebView2 boundary

This is **not** a generic "remove all Edge stuff" script. We strip the Edge **browser** binary, but leave the **WebView2 Runtime** alone.

Why: the WebView2 Runtime is the rendering engine behind the Start menu's web-results pane, the Widgets surface, the Settings app's payment pages, and several other Win11 shell surfaces. Removing it leaves the system functional-but-broken in subtle ways (no Start search results, blank Widgets panel, etc.). Upstream tiny11builder removes both; tiny11options keeps the Runtime so the resulting OS still feels "stock Win11" minus the bloat.

The catalog item `remove-edge` controls Edge browser; `remove-edge-webview` (on by default) removes `Windows\System32\Microsoft-Edge-Webview`, a separate copy inside Windows. It is not the WebView2 Runtime, which stays. Windows search uses this copy when it is there, and the Runtime when it is not. A Windows update can bring the copy back. The post-boot cleanup then empties the folder at once; if the empty folder is still in use, it goes at a cleanup after the next restart.

## Catalog

Single source of truth: [`catalog/catalog.json`](catalog/catalog.json). 10 categories, 75 items, every item traceable to the legacy upstream removal list.

Each item has:
- `id` — stable identifier used in profile JSONs
- `category` — one of the 10 categories (`store-apps`, `xbox-and-gaming`, `communication`, `edge-and-webview`, `onedrive`, `telemetry`, `sponsored`, `copilot-ai`, `hardware-bypass`, `oobe`)
- `displayName` / `description`
- `default` — `apply` (remove/tweak) or `skip` (keep)
- `actions` — one or more typed action records (`registry`, `registry-pattern-zero`, `provisioned-appx`, `filesystem`, `scheduled-task`)
- `runtimeDepsOn` — array of other item ids this item needs in order to work. Keeping an item also keeps, and locks, the items it needs. No catalog item uses it today

To add a new removal: append a new item to `catalog.json` matching the schema, run `pwsh -File tests/Run-Tests.ps1` (the catalog is checked when it is loaded: missing fields, unknown types and repeated ids are errors), and submit a PR or just commit on your own fork.

## Profile examples

Four profiles are provided in [`config/examples/`](config/examples/):

| Profile | Purpose |
|---|---|
| `tiny11-classic.json` | Mirrors the upstream tiny11builder removal list — the closest analog to "what tiny11builder produces" |
| `keep-edge.json` | Like classic, but keeps Microsoft Edge (still removes everything else) |
| `keep-edge-and-clipchamp.json` | Demonstrates pinning multiple keep-list items at once (used by smoke testing) |
| `minimal-removal.json` | Conservative — removes only obvious bloat (Xbox, Solitaire, Teams chat icon) and compresses the system files, keeps everything else |

A profile JSON has shape `{ "version": 1, "selections": { "<item-id>": "apply"|"skip", ... } }` and only needs to list items that diverge from the catalog defaults. The `minimal-removal.json` profile leverages this asymmetrically: it lists ~64 items as `skip` (to override the default-apply for items you want to KEEP) and omits the 11 items it applies (the Xbox and gaming category, the chat-icon tweak and `tweak-compact-install`) so they take the catalog's default `apply` state. An ID the catalog does not have is an error, in the wizard and with `-Config`: ignoring a typing mistake would remove an item you meant to keep.

## System requirements

- Windows 11 host (10 may work for scripted builds; the wizard requires WebView2 Runtime, which is preinstalled on Win11)
- **Host architecture: x64.** The bundled `tiny11options.exe` launcher is published `win-x64` only and rejects non-x64 hosts at startup (see [Architecture and language support](#architecture-and-language-support) below).
- Windows PowerShell 5.1 (`powershell.exe`, built into every Windows install) is sufficient for the wizard and for scripted builds; PowerShell 7+ (`pwsh.exe`) also works for `tiny11maker.ps1`
- Microsoft Edge WebView2 Runtime (preinstalled on Win11; on Win10, install from https://developer.microsoft.com/microsoft-edge/webview2/)
- About 15 GB free, or more, for the scratch directory (by default on the drive with your user profile) and the output ISO. The build checks free space only on the output drive, and only when it replaces an existing ISO
- Internet access when the build starts, unless the Deployment Tools of the Windows ADK are installed. The build then downloads `oscdimg.exe`, which writes the ISO, from Microsoft; a copy from an earlier build in the same scratch folder is used again. If the download fails, the build stops before it copies the source
- A Windows 11 ISO (Microsoft media-creation-tool, direct ISO download, or VL/MSDN multi-edition).

`tiny11options.exe` asks for administrator rights when it starts. `tiny11maker.ps1` does too, but not with `-NonInteractive`: start those runs from an elevated terminal.

## Architecture and language support

### Source ISO architecture (the BUILD INPUT)

**Both x64 (amd64) and arm64 source ISOs are supported.** Microsoft distributes Windows 11 arm64 ISOs at https://www.microsoft.com/en-us/software-download/windows11arm64 (separate page from the x64 download — the standard Media Creation Tool cannot create arm64 installation media).

Core mode auto-detects the source architecture via `dism /Get-WimInfo` and selects the right WinSxS keep-list (31 entries for amd64, 33 for arm64). Standard (Worker) mode is architecture-neutral — the catalog actions operate on language- and arch-agnostic paths (appx package families, registry paths, filesystem locations), and the answer file is written for the architecture of the image. An image of any other architecture is refused, in both modes.

### Host architecture (what RUNS the build)

**The bundled `tiny11options.exe` launcher is win-x64 only.** On Windows-on-ARM64 hosts (Surface Pro X / 9 / 11 SQ3 / X Elite, Copilot+ PCs with Snapdragon X Elite/Plus), the launcher rejects the host at startup with a clear message rather than running under PRISM emulation and surfacing as mysterious WebView2 / pwsh / Velopack failures three minutes into a build.

**Workaround for arm64 hosts**: use `tiny11maker.ps1`, which has no wizard. The build pipeline itself is fully arm64-compatible.

```powershell
# From an elevated Windows PowerShell 5.1 terminal
powershell -NoProfile -ExecutionPolicy Bypass -File tiny11maker.ps1 `
    -Source 'C:\path\to\Win11_arm64.iso' `
    -Edition 'Windows 11 Pro' `
    -OutputPath 'C:\out\tiny11-arm64.iso' `
    -NonInteractive
```

Native arm64 launcher support is tracked as a deferred follow-up for when arm64 user demand materializes (~5% of the Win11 installed base today, growing).

### Source ISO language

**All Windows 11 primary Language Packs are supported, including Serbian Latin.** Core mode auto-detects the source ISO's UI language via `dism /Get-Intl`, parses the BCP-47 locale tag (`en-US`, `de-DE`, `ja-JP`, `zh-CN`, `zh-TW`, `sr-Latn-RS`, etc.), and interpolates it into 4 of the 12 system-package removal patterns: `Microsoft-Windows-LanguageFeatures-{Handwriting,OCR,Speech,TextToSpeech}-{lang}-Package`. Worker mode doesn't touch LanguageFeatures-* packages so language detection isn't relevant there.

If detection fails (marker line absent, malformed), the language code defaults to `en-US` and the four LanguageFeatures-* removals no-op on non-English images. The detection logic is covered by ~45 Pester regression tests against every Language Pack tag Windows ships, plus defensive coverage for longer BCP-47 forms that Microsoft uses in LIPs today and might promote to primary Language Packs in future releases.

> **Note on Windows Defender language**: regardless of source ISO language, post-trim Windows Defender may surface in English on some images even when the rest of the UI is localized. This is a side-effect of the LanguageFeatures-* removal stripping Defender's localized resource fallback chain, not a detection bug. It's been observed on upstream tiny11builder (e.g. issue #507 on a zh-CN source) and the same constraint applies here. Workaround: keep `LanguageFeatures-*` packages by removing the relevant Core mode patterns from the build — but be aware the savings from that removal are non-trivial.

## Known caveat — pwsh-from-pwsh invocation

`pwsh.exe` invoked from another `pwsh.exe` terminal (`pwsh → pwsh -File tiny11maker.ps1`) **deterministically produces ISOs that fail Win11 25H2 Setup product-key validation**, even though the build output is content-identical to working invocations. Mechanism is unknown; full investigation 2026-05-04 → 2026-05-06 confirmed every byte of the produced ISO matches a working build except for `reg.exe` timestamp/sequence noise inside hives.

The script blocks this combination at runtime with a clear error message. **Workaround**: launch `tiny11maker.ps1` from a `cmd.exe` or Windows PowerShell 5.1 terminal — or simply use the bundled `tiny11options.exe` launcher, which sidesteps the caveat entirely by always running the build under Windows PowerShell 5.1 (and needs no `pwsh` install at all).

Five working invocation patterns:
- `cmd → powershell -File tiny11maker.ps1` ✅
- `cmd → pwsh -File tiny11maker.ps1` ✅
- `powershell → powershell -File tiny11maker.ps1` ✅
- `powershell → pwsh -File tiny11maker.ps1` ✅
- `pwsh → powershell -File tiny11maker.ps1` ✅

One blocked:
- `pwsh → pwsh -File tiny11maker.ps1` ❌ (rejected at startup with workaround instructions)

## Running tests

```powershell
pwsh -NoProfile -File tests/Run-Tests.ps1
```

The runner pins Pester 6.3.0 (its `PESTER_PIN` line is the only place the version lives; CI reads it from there) and runs the suite in a fresh process. `-Tag` / `-ExcludeTag` filter as before. A skipped or inconclusive test fails the run, unless the filter left it out. Without administrator rights, add `-ExcludeTag Synthetic`.

The test suite spans **Pester** (PowerShell module behavior — catalog parsing + schema validation, the selection / reconcile / lock model, registry-hive helpers, the four typed action handlers, the action dispatcher, ISO mounting + edition enumeration, autounattend templating + drift detection, Worker / Core dispatch, the bridge protocol, WebView2 SDK detection, and the post-boot cleanup generator) and **xUnit** (the .NET launcher — bridge contracts, manifest + embedded-resource extraction/drift, path validation, the architecture gate, and headless runs, plus tests that use the wizard's page in a headless browser with a stand-in for the launcher). The live counts come from the runs themselves — `pwsh -NoProfile -File tests/Run-Tests.ps1` for Pester, `dotnet test` for xUnit — rather than a hardcoded figure that drifts every release.

Build path and ISO install are smoke-tested via three documented matrices: the v1.0.1 baseline at `docs/superpowers/smoke/2026-05-12-post-boot-cleanup-smoke.md` (P1-P9 all PASS), the v1.0.3 cycle matrix at `docs/superpowers/smoke/2026-05-14-v1.0.3-catalog-and-logging-smoke.md` (P1-P9 + A11-I3-S2 + A13-S1..S4 all PASS; A11-I3-S1 N/A on 25H2 with documented indirect-verification rationale; Findings 1, 3, 4 captured as informational), and the v1.0.30 final-cut regression matrix at `docs/superpowers/smoke/2026-05-31-v1.0.30-final-cut-smoke.md` (P1-P9 + P9-static + additives, 16/16 PASS, signed off 2026-05-31). The automated tests run the build pipelines and the wizard's page with stand-ins for DISM and the launcher; a real build and install is still checked by hand.

## VM testing recommendations

Built ISOs target Hyper-V Generation 2 + VirtualBox + VMware. Hybrid BIOS+UEFI bootable.

Recommended verification after install:
- Reach OOBE; complete with the local-account workaround if `tweak-bypass-nro` is applied.
- Boot to desktop; open Start menu and search for "edge" — expect web results to render (proves WebView2 Runtime is intact, if `Windows\System32\Microsoft-Edge-Webview` is not there).
- Open Widgets via the taskbar — expect content to load (also WebView2-dependent).
- Verify the apps you removed are gone and the apps you kept (e.g., Edge if `keep-edge.json`) are present.

For headless validation, `dism /Get-WimInfo /WimFile:<your-iso>\sources\install.wim` shows what made it through.

## Contribution / fork boundary

This is a standalone hard fork. Issues and PRs filed here will not be propagated upstream. If you'd like changes to land in the upstream `ntdevlabs/tiny11builder`, file there separately.

## Security

Security vulnerability reports go through GitHub's private advisory flow:

**[Report a vulnerability](https://github.com/bilbospocketses/tiny11options/security/advisories/new)**

See [`SECURITY.md`](SECURITY.md) for scope, response expectations, and what to include. Acknowledgement within 72 hours.

## License / credits

Originally based on [`ntdevlabs/tiny11builder`](https://github.com/ntdevlabs/tiny11builder) by NTDEV. The upstream project's removal lists, registry tweaks, and overall approach inform the catalog. Refer to the upstream repository for license and contributor history.

Fork additions (catalog schema, selection/reconcile model, WebView2 + WPF wizard, Pester test suite) by the tiny11options maintainers.
