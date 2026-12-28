# Contributing to tiny11options

Thanks for your interest. This document covers the essentials for getting a development environment running, the code-style bar, and how to land changes.

This project is a standalone fork; we do not contribute back to the upstream `ntdevlabs/tiny11builder` repo.

## Prerequisites

- **PowerShell 5.1** (Windows built-in) — the app runs every build in it, so the build scripts and `src/` modules must work there, not only in PowerShell 7+
- **.NET 10 SDK** (pinned via `global.json`) — install the matching SDK from [dotnet.microsoft.com](https://dotnet.microsoft.com/download)
- **WebView2 Runtime** — bundled with modern Windows 11 / Edge; install from Microsoft if missing for older hosts
- **Pester 6.1.0** — pinned in `tests/Run-Tests.ps1` (its `PESTER_PIN` line; CI reads the same line). Install via `Install-Module -Name Pester -RequiredVersion 6.1.0`
- A Windows 10/11 host (the app builds and runs Windows-only; ISO modification requires `dism.exe` + `oscdimg.exe` + `reg.exe`)

## Setup

```bash
git clone https://github.com/bilbospocketses/tiny11options.git
cd tiny11options
dotnet restore tiny11options.sln
dotnet build tiny11options.sln -c Release
```

For local development, the launcher runs the WebView2 UI plus the PowerShell modules; launch it via `dotnet run --project launcher/tiny11options.Launcher.csproj`.

To build an ISO from a checkout without the launcher, use the command-line script, from an elevated Windows PowerShell terminal:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tiny11maker.ps1 -Source "C:\path\to\Win11.iso" -Edition "Windows 11 Pro" -OutputPath "C:\out\tiny11.iso" -NonInteractive
```

It opens no window; the wizard is in the launcher only.

## Development Workflow

```bash
dotnet build tiny11options.sln -c Release           # incremental build
dotnet test launcher/Tests/tiny11options.Launcher.Tests.csproj -c Release  # xUnit (C# launcher tests)
pwsh -NoProfile -File tests/Run-Tests.ps1            # Pester (PowerShell module tests)
```

The Pester runner re-launches itself in a fresh `pwsh -NoProfile -NonInteractive` and imports exactly the pinned Pester (6.1.0), so an already-loaded Pester in your shell cannot win over the pin and the suite cannot silently drift to whatever the gallery calls latest. `-PesterVersion` trials a newer engine without editing the pin. A skipped or inconclusive test fails the run. The `Synthetic` tests need administrator rights: without them, run with `-ExcludeTag Synthetic`.

## Project Structure

```
tiny11options/
├── tiny11maker.ps1                  Command-line build (no window)
├── tiny11Coremaker.ps1              Reference only: the script Core mode was made from; refuses to run
├── tiny11maker-from-config.ps1      What the wizard runs for a Standard build
├── tiny11Coremaker-from-config.ps1  What the wizard runs for a Core build; also the command line for Core
├── tiny11-iso-validate.ps1          ISO sanity check
├── tiny11-profile-validate.ps1      Profile JSON schema check
├── tiny11-cancel-cleanup.ps1        Discards the mount and deletes the work folders of a build
├── autounattend.template.xml        Bundled autounattend template (embedded in the exe; no runtime fetch as of v1.0.28)
├── catalog/                         Removal lists, registry tweaks, capability deprovisioning data
├── config/                          Example JSON profiles for -Config and "Load profile"; nothing loads them by itself
├── src/                             PowerShell modules (Tiny11.*.psm1)
├── ui/                              WebView2 UI assets (index.html, app.js, style.css)
├── launcher/                        .NET 10 WebView2 host
│   ├── tiny11options.Launcher.csproj
│   └── Tests/                       xUnit test project
├── tests/                           Pester tests + Run-Tests.ps1 runner
└── docs/                            Specs, plans, smoke evidence
```

## Code Style

- **PowerShell:** verb-noun cmdlet naming; `Set-StrictMode -Version Latest` at module top; `$ErrorActionPreference = 'Stop'`; no aliases in scripts (`Get-ChildItem`, not `gci`)
- **C# 13 / .NET 10:** nullable reference types enabled; file-scoped namespaces; primary constructors welcome; `dotnet format` clean before commit
- **No PowerShell string interpolation into native commands** — use parameter binding / argument arrays; `Invoke-RegCommand` (in `src/Tiny11.Hives.psm1`) wraps `reg.exe` safely
- **Offline registry hives: `reg.exe` only — never the .NET registry provider.** Read/write loaded offline hives via `reg.exe` (`Invoke-RegCommand` / `Get-Tiny11RegValueNames` / `Test-Tiny11HiveLoaded`), never `Get-Item`/`Set-ItemProperty`/`Test-Path` on `HKLM:\z*`. The provider caches an in-process hive handle that survives `reg unload` and locks `Dismount-WindowsImage -Save` ("being used by another process"). Enforced by `tests/Tiny11.OfflineHive.NoProvider.Drift.Tests.ps1`. Start every Windows tool of the build from `%SystemRoot%\System32`, never from `%PATH%`: `Invoke-Tiny11HostTool` does that and returns the exit code, which the caller must check.
- **Logging:** do not `Write-Host` in PS modules: the launcher reads the build's standard output as JSON lines. Report progress through the `-ProgressCallback` the pipeline passes in; the wrapper scripts turn it into those lines (`Write-Marker`). In Core code, `Write-CoreLog` writes to the build log
- **Work folders:** a build creates its folders with `Initialize-Tiny11WorkDir` and deletes them with `Remove-Tiny11WorkDir` (`src/Tiny11.Wim.psm1`). They put a marker file beside each folder and never touch one without it: a scratch folder can hold the user's own files
- **One build at a time:** anything that loads hives or mounts an image holds the lock from `Enter-Tiny11BuildLock`
- **No AI-generated attribution lines** in commit messages

## Tests

- **xUnit (`launcher/Tests/tiny11options.Launcher.Tests.csproj`)** — launcher bridge, extraction of the embedded files, path validation, headless runs. `launcher/Tests/Ui` opens the real `ui/` page in a headless browser with a stand-in for the launcher; it uses the Edge that Windows has, or the Chromium executable named in `TINY11_UI_BROWSER`
- **Pester (`tests/`)** — PowerShell module behavior, both build pipelines with stand-ins for DISM and the other tools, catalog application, registry tweaks, answer file, post-boot scripts, profile validation

Any PR that changes catalog application, registry editing, bridge contracts, or the build pipeline MUST include or update a test.

## Specs and Plans

Larger features go through a spec → plan → implementation cycle:

- **Specs:** `docs/superpowers/specs/YYYY-MM-DD-<topic>-design.md`
- **Plans:** `docs/superpowers/plans/YYYY-MM-DD-<topic>.md`
- **Smoke evidence:** `docs/superpowers/smoke/YYYY-MM-DD-<topic>.md`

Existing specs and plans in `docs/superpowers/` are useful reading before proposing architectural changes. They are frozen snapshots — do not retroactively edit them.

## Commit Messages

Follow conventional-commit-style prefixes: `feat:`, `fix:`, `refactor:`, `docs:`, `style:`, `chore:`, `build:`, `test:`, `ci:`.

Keep the subject line short and imperative. Wrap the body at 72 columns. Reference issue numbers when applicable.

Do not include AI-generated attribution lines in commit messages.

## Pull Requests

- Keep PRs focused on one concern. Big refactors are easier to review as a series of small commits than one sprawling patch.
- Update `CHANGELOG.md` under `[Unreleased]` for any user-visible change.
- Update `README.md` when behavior the user sees changes.
- Update `docs/superpowers/smoke/` if the PR landed via a manual smoke matrix.

## Branch Strategy

`main` is the development branch. PR-gated as of v1.0.23: all changes go branch → PR → `build-and-test` green → squash-merge.

## Reporting Bugs

Open an issue on GitHub with:

- Expected vs actual behavior
- Windows version (10/11, build number)
- .NET runtime version (`dotnet --info`)
- Relevant excerpt from the launcher / build logs
- ISO source description (Windows 11 Pro/Home/Enterprise, build, language) if the bug is build-related

## Reporting Security Issues

Do **not** file a public issue. See `SECURITY.md` for the private reporting flow.
