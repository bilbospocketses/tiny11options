# tiny11options launcher

Native C# WPF + WebView2 + Velopack-updated launcher for tiny11options.
Produces a single self-contained `.exe` that hosts both:

- **GUI mode** (no args) -- WPF + WebView2 wizard with 3-step flow (Source, Customize, Build)
- **Headless mode** (CLI args) -- spawns `powershell.exe` running `tiny11maker.ps1` against the provided source / edition / output paths

Target framework: `net10.0-windows` (LTS through Nov 2028). The WebView2 SDK is the `Microsoft.Web.WebView2` NuGet package, at the version in the project file. WPF enabled, WinForms disabled. Per-monitor V2 DPI awareness.

## Local build

```powershell
dotnet build launcher/tiny11options.Launcher.csproj
dotnet test launcher/Tests/tiny11options.Launcher.Tests.csproj
```

The xUnit test project lives at `launcher/Tests/`. Pester tests for the PowerShell side are under `tests/` at the repo root. Run those with `pwsh -NoProfile -File tests/Run-Tests.ps1` (Pester pinned at 6.3.0 on that file's `PESTER_PIN` line).

## Local single-file publish

```powershell
dotnet publish launcher/tiny11options.Launcher.csproj `
    -c Release -r win-x64 `
    -p:PublishSingleFile=true -p:SelfContained=true -p:IncludeAllContentForSelfExtract=true `
    -o dist/raw/
```

Output: `dist/raw/tiny11options.exe` (~135 MB self-contained -- includes .NET runtime, WPF, WebView2 SDK, and all embedded PS scripts + UI resources).

**Where the files go:** the scripts and the page are extracted to `%ProgramData%\tiny11options\resources\<version>` and `%ProgramData%\tiny11options\ui\<version>`. Only administrators can change that folder, because the app runs the scripts as administrator. Every start compares the files with the ones inside the `.exe` and replaces those that differ or are missing. Folders of other versions are deleted, unless a launcher of that version is running. If `%ProgramData%\tiny11options` exists but other programs can change it, it is renamed to `tiny11options.untrusted-<id>` and a new one is made.

Headless runs use the same `resources` folder, and leave it in place at the end; they extract no page.

Settings (`settings.json`) and the browser data of the page (`webview2-userdata`), which hold the theme, are in `%LOCALAPPDATA%\tiny11options-data`. They are not in `%LOCALAPPDATA%\tiny11options`, because the app is installed there: an uninstall deletes that folder, and a newer `Setup.exe` replaces it as a whole. Version 1.0.32 and older kept them there; the first start after an update copies the settings and moves the browser data. Version 1.0.31 and older also kept `resources-cache` and `ui-cache` there. Nothing uses these two caches any more, and the app does not delete them: you may delete them yourself.

The suggested scratch folders are in `%LOCALAPPDATA%\tiny11options-scratch`. Uninstalling leaves that folder, `%LOCALAPPDATA%\tiny11options-data` and `%ProgramData%\tiny11options` behind. You can delete them when neither the app nor a build is running.

Local builds are **unsigned**, and so are the releases so far. Release builds will be signed via Microsoft Trusted Signing once its Azure account is ready (see Trusted Signing section below).

## Headless mode quick reference

```powershell
dist/raw/tiny11options.exe -NonInteractive `
    -Source "D:\Win11_25H2.iso" `
    -Edition "Windows 11 Pro" `
    -OutputPath "C:\out\tiny11.iso" `
    -ScratchDir "C:\Temp\scratch"
```

Run it from an elevated terminal. Relative paths are read from the folder you run it in, `-NonInteractive` is added when it is missing, and the other arguments pass through to `tiny11maker.ps1`; `Get-Help .\tiny11maker.ps1 -Detailed` lists them. Without `-ScratchDir` the build uses a new folder, `%LOCALAPPDATA%\tiny11options-scratch\tiny11-<hex>`. Without `-OutputPath` the ISO is `tiny11.iso` in the folder given with `-ScratchDir`, or, without that too, `<Documents>\tiny11_outputs\tiny11.iso`.

The launcher reads the build's output and errors and prints both to the console it was started from, or to a new console when there is none. Ctrl+C ends the build with everything it started, runs `tiny11-cancel-cleanup.ps1` on its work folders, unmounts the source ISO and exits with 14; a second Ctrl+C leaves at once, also with 14. The build is in a Windows job that ends with the launcher, so closing the terminal ends it too; the cleanup is not, and goes on by itself. The other exit codes are in the [main README](../README.md#exit-codes).

## Trusted Signing -- one-time setup

Once this is set up, the release workflow signs `tiny11options.exe`, `Update.exe` and `Setup.exe` via Microsoft Trusted Signing (rebranded by Microsoft in 2025 as **Artifact Signing**; same service, different blade name in Azure Portal).

**For the verbose, click-by-click walkthrough**, see [`docs/release-signing-setup.md`](../docs/release-signing-setup.md). That document covers: collecting your existing Artifact Signing values, creating the App Registration with OIDC federation, assigning the signing role, adding the 5 GitHub repo secrets, and running a test release to validate the wiring before the first signed one.

**Quick reference for what gets configured:**

| Where | What |
|---|---|
| Azure Portal -> Microsoft Entra ID -> App registrations | Create app `tiny11options-github-signer` |
| App registration -> Certificates & secrets -> Federated credentials | Add credential for repo `bilbospocketses/tiny11options`, entity type **Environment**, name `release` (Azure accepts no tag pattern) |
| Artifact Signing -> Certificate profile -> Access control (IAM) | Assign role **Artifact Signing Certificate Profile Signer** to the App Registration |
| github.com -> Settings -> Secrets and variables -> Actions | Add 5 secrets (table below) |

**The 5 repo secrets:**

| Secret | Source |
|---|---|
| `AZURE_TENANT_ID` | App Registration Overview -> Directory (tenant) ID |
| `AZURE_CLIENT_ID` | App Registration Overview -> Application (client) ID |
| `TRUSTED_SIGNING_ENDPOINT` | Artifact Signing Account Overview -> Endpoint URI (e.g. `https://eus.codesigning.azure.net`) |
| `TRUSTED_SIGNING_ACCOUNT` | Artifact Signing Account name |
| `TRUSTED_SIGNING_CERT_PROFILE` | Certificate Profile name within that account |

**Strongly recommended after setup:** push a test tag first, for example `v1.0.32-smoketest`. It runs the whole pipeline and ends in a draft prerelease that no installed copy sees. See `docs/release-signing-setup.md` Part 5.

## Release pipeline

CI workflow lives at `.github/workflows/release.yml`. Triggers on `v*` tag push.
Steps:

1. Check that the tag is `v` plus the `<Version>` in the project file (a suffix such as `-smoketest` is allowed), that `app.manifest` agrees, and that the commit is on `main`
2. Restore, switch long paths off (`LongPathsEnabled` = 0, as on a user's PC), xUnit test + Pester test; a skipped test fails the run
3. `dotnet publish` self-contained single-file -> `dist/raw/`
4. Install `vpk` at the version of the `Velopack` package in the project file
5. Sign in to Azure (only when the signing secrets exist)
6. `vpk pack` -> `dist/releases/`; it signs while it packs when step 5 ran
7. Check that each release file exists exactly once, then attest them
8. `gh release create` with release notes pulled from `CHANGELOG.md` matching the tag version; a tag with a suffix becomes a draft prerelease

## Update channel

The launcher's `VelopackUpdateSource` polls GitHub releases at
`https://github.com/bilbospocketses/tiny11options` (configured in
`launcher/MainWindow.xaml.cs`). The update notifier fires on app launch and surfaces
a passive update badge near the theme toggle when a newer stable release is
available. Prereleases are filtered out (`GithubSource(..., prerelease: false)`).
An update is refused while a build or cleanup runs, because installing it restarts the app.
