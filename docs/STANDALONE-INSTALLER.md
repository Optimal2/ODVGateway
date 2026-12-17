# Standalone MSI installer

## Toolchain and licence

**Decision, read on 2026-12-15: use WiX Toolset 5.0.2 under the Microsoft Reciprocal License (MS-RL), with no Open Source Maintenance Fee (OSMF).** The SDK is pinned exactly in `installer/ODVGateway.Installer.wixproj`.

### Licence and fee findings

The [WiX licence and lifecycle page](https://wixtoolset.org/about/license/) places the source code under MS-RL. It also quotes the .NET Foundation's clarification that installer packages merely produced by WiX are normally not derivative works of WiX; the product files in the MSI can retain their own licence. Changes distributed as part of the WiX Toolset itself remain subject to MS-RL.

The current [OSMF page](https://wixtoolset.org/osmf/) and [fee introduction and version clarification](https://github.com/wixtoolset/issues/issues/8974) establish that the fee started with WiX v6. It does not apply to the existing WiX v5 releases. The fee terms apply to use of the maintained binary releases, including the NuGet SDK used here; they do not change the MS-RL source licence.

| Candidate | Status for a company shipping a commercial product |
| --- | --- |
| WiX 7.0.1, the newest release | OSMF v1.1 applies to revenue-generating use of the binaries when annual gross revenue is at least US$10,000. An existing paid support or maintenance agreement with the maintainers provides an exemption. WiX v7 also requires explicit EULA acceptance before building. |
| WiX 6.0.2 | OSMF v1.0 applies to revenue-generating use, without the later US$10,000 threshold. A commercial company therefore pays while using it in a revenue-generating product. |
| WiX 5.0.2, the newest release before the fee | No OSMF applies. A commercial company can use the published SDK to build and ship its MSI without paying FireGiant or GitHub Sponsors. This is the selected version. |

For the fee-based versions, the [published WiX sponsorship tiers](https://github.com/wixtoolset/issues/issues/8974) are US$10/month for organizations with fewer than 20 people, US$40/month for 20-100 people, and US$60/month for more than 100 people (US$120, US$480, or US$720 per year respectively). The [GitHub Sponsors FAQ](https://github.com/sponsors/wixtoolset) says one payment covers the organization and all its products, including a free product made by a revenue-generating organization. WiX Developer Direct is a separate support offering, [starting at US$6,500/year](https://www.firegiant.com/pricing/), and includes the fee.

### Maintenance and security status

WiX v5 is no longer maintained for community users. The project's [lifecycle table](https://wixtoolset.org/about/license/) ended consumer security fixes for v5 on **2026-02-05**. Commercial extended support is available separately. This is a deliberate trade-off to avoid the OSMF, not a claim that v5 is still serviced.

The selected release includes the fixes for all three WiX security advisories found on the project's advisory list when read on 2026-12-15:

- [GHSA-7wh2-wxc7-9ph5 / CVE-2024-24810](https://github.com/wixtoolset/issues/security/advisories/GHSA-7wh2-wxc7-9ph5), Burn DLL redirection, fixed in the v4 line in 4.0.4 and present in v5 from its first release.
- [GHSA-rf39-3f98-xr7r / CVE-2024-29187](https://github.com/wixtoolset/issues/security/advisories/GHSA-rf39-3f98-xr7r), Burn binary hijacking as SYSTEM, fixed in the v4 line in 4.0.5 and included in v5.0.0.
- [GHSA-jx4p-m4wm-vvjg / CVE-2024-29188](https://github.com/wixtoolset/issues/security/advisories/GHSA-jx4p-m4wm-vvjg), elevated directory deletion through `RemoveFolderEx` and a junction, fixed in the v4 line in 4.0.5 and included in v5.0.0.

The [release notes](https://wixtoolset.org/docs/releasenotes/) confirm that v5.0.0 contains the latter two security fixes; v5.0.2 is a later servicing release in that line. WiX 7.0.1 also removed an unnecessary transitive .NET assembly after an October 2026 security update. The [maintainers' explanation](https://www.firegiant.com/blog/2026/10/26/wix-v701-is-now-available/) says WiX did not expose that dependency vulnerability; it was removed to produce a clean package for security scanners. It is therefore not a known unpatched WiX vulnerability that blocks use of 5.0.2. The unsupported status still requires monitoring before and during subsequent installer work.

### Restore mechanism

An SDK-style `.wixproj` is used instead of a global WiX installation or a dotnet local-tool manifest. `dotnet restore` obtains the exact `WixToolset.Sdk` NuGet package and `dotnet build` invokes it directly. The production build script supplies the payload and generated WiX file list to that project. No WiX extension is currently needed; any extension added later must be pinned to **5.0.2**, not a floating version.

The `installer/` subtree is isolated with its own `Directory.Build.props` and `Directory.Build.targets` so the WiX project does not inherit the root `Directory.Build.props` (Roslyn analyzers, code-style switches, and the shared `OpenModulePlatform.DeterministicStaticWebAssets.targets` import that the .NET Web SDK builds need). The OMP artifact path stays byte-identical because `installer/` is intentionally outside `scripts/omp/` and `src/`, so the OMP packaging pipeline never imports these files.

From a clean checkout, run the production build script from the repository root with a distribution zip:

```powershell
pwsh -NoProfile -NonInteractive -File .\scripts\build-standalone-installer.ps1 -PublishZip .\ODVGateway-v0.1.46.zip -Version 0.1.46
```

The script restores the pinned SDK as part of `dotnet build` and extracts the zip into a unique temporary `.work-*` directory below the selected output directory. The generated `GeneratedPayload.wxs` and all WiX/MSBuild intermediate output also stay in that per-build directory, so concurrent builds from one checkout cannot mix payload lists or intermediate files. The work directory is removed when the build finishes. The MSI is written as `ODVGateway-<version>.msi` under `artifacts/standalone-installer/` by default. `installer/bin/`, `installer/obj/`, and `artifacts/standalone-installer*/` are generated, git-ignored output.

## Building the MSI

`scripts/build-standalone-installer.ps1` builds the production per-machine installer on Windows. It requires the .NET SDK and PowerShell; the `-Tag` input and the publication script also require GitHub CLI (`gh`). The SDK-style project restores the exactly pinned WiX SDK through NuGet, so a clean checkout needs no global WiX installation or separate tool manifest.

Choose exactly one distribution input:

- `-PublishZip <path>` uses an existing `ODVGateway-<tag>.zip` file.
- `-Tag vX.Y.Z` downloads that asset from the existing GitHub release with `gh release download`.

The payload is the **contents** of the archive (the files at the zip root). The build extracts every payload file and generates a per-build `GeneratedPayload.wxs` with deterministic component identities while preserving subdirectories and empty leaf directories.

The MSI product version defaults to `<Version>` in `Directory.Build.props`. An explicit `-Version X.Y.Z` overrides it and is required when `-Tag` names a different version than the checkout's `<Version>`. Windows Installer limits apply: major and minor must be at most 255, and build at most 65535.

From the repository root:

```powershell
pwsh -NoProfile -NonInteractive -File .\scripts\build-standalone-installer.ps1 -Tag v0.1.46
pwsh -NoProfile -NonInteractive -File .\scripts\build-standalone-installer.ps1 -PublishZip .\ODVGateway-v0.1.46.zip -Version 0.1.46
```

The output is `ODVGateway-<version>.msi` under `artifacts/standalone-installer/` by default; `-OutputDirectory` selects another destination. The script prints the input zip and output MSI SHA-256 hashes. A clean checkout restores the pinned SDK as part of `dotnet build`. The `artifacts/standalone-installer*/` output directories are generated and git-ignored.

### Optional signing during the build

`-Sign` calls the payload signing helper `scripts/sign-standalone-payload.ps1` first (so first-party binaries are signed before WiX runs), then signs the MSI itself through the external signing helper. By default that is the sibling OpenModulePlatform clone's `scripts/deployment/sign-artifacts.ps1`; `-SignScript` selects another local path. The MSI helper is invoked as `-Path <msi> -IncludePattern 'ODVGateway-*.msi' -SkipIfUnconfigured`. Signing logic and its configuration stay outside this public repository.

When the payload signing helper signs first-party binaries (`ODVGateway.dll`, `ODVGateway.exe`, and any other `AssemblyName` declared under `src/`) it writes `ODVGateway-<version>.signed-files.json` next to the MSI. The MSI extraction test below uses that manifest to recognise the only files whose bytes are allowed to differ from the zip.

If the MSI signing helper is missing or exits successfully after using `Write-Host` to report `Trusted Signing is not configured`, `-Sign` emits a `Signing not configured:` warning and succeeds with an unsigned MSI. With `-Sign -RequireSignature`, the same condition fails the build. When the helper runs but the MSI signature status is other than `Valid`, the build reports `Signing failed:` as a warning with `-Sign` alone and as an error with `-Sign -RequireSignature`. An error from the helper itself fails either build.

```powershell
pwsh -NoProfile -NonInteractive -File .\scripts\build-standalone-installer.ps1 -Tag v0.1.46 -Sign -RequireSignature
```

## Administrator-edited files

The inventory below was checked against the actual `ODVGateway-v0.1.46.zip` release asset. Paths are relative to `INSTALLFOLDER`, which receives the **contents** of the publish output at the zip root. The same list is machine-readable in `scripts/standalone-installer-admin-files.json`. In that file an exact entry takes precedence over a glob, and an `admin-created` glob describes only files absent from the publish zip. `appsettings.Development.json` ships in the zip but is an ordinary application file, not part of the inventory: it never loads in production (only with `ASPNETCORE_ENVIRONMENT=Development`).

| Path | In zip? | Category | Evidence that an administrator edits or creates it |
| --- | --- | --- | --- |
| `web.config` | Yes | `shipped-editable` | The shipped file ships with `maxUrl="65536"` and `maxQueryString="65536"` so the WebClient `sessiondata` query handoff can carry large case selections (`src/ODVGateway/web.config:42-49`). It does **not** add `Referrer-Policy` or `Content-Security-Policy`; the application middleware is the header's only owner (`src/ODVGateway/web.config:8-35`). Per-deployment tightening of `maxUrl`, `maxQueryString`, `maxAllowedContentLength` and stdout logging happens in this file (`README.md:329-333`, `SECURITY.md:181-187`). |
| `appsettings.json` | Yes | `shipped-editable` | Per-deployment configuration. Replaces the shipped sample paths with deployment-specific values: `openDocViewerDistPath`, `trustedSourceRoots`, `webClientHandoff.allowedInitiatorUrls`, `AllowedHosts`, `metadataAliases`, `contentSecurityPolicy`, `logDirectory` and the reverse-proxy / forwarded-header / source-transport knobs (`README.md:113-122`, `README.md:308-312`, `README.md:357-366`, `SECURITY.md:210-212`, `src/ODVGateway/appsettings.json:9-15`, `src/ODVGateway/appsettings.json:40-110`). |
| `appsettings.Development.json` | Yes | ordinary application file | Ships with development-only values and loads only when `ASPNETCORE_ENVIRONMENT=Development`, so an upgrade overwrites it like any other application file. It is intentionally **not** `shipped-editable`: `Permanent` + `NeverOverwrite` would freeze a stale development copy on the machine forever. Deployments that need development values re-apply them after an upgrade. |
| `logs/**` | No | `admin-created` | NLog writes to `${basedir}/logs` (configurable, `src/ODVGateway/appsettings.json:14`, `:18-19`). The directory is deployment-owned runtime data and must survive upgrade, repair and uninstall so log history is not silently lost. The shipped template only references the directory; no file in it ships. |

The OMP packaging pipeline does **not** ship an `appsettings.json` inside the MSI's payload: `build-repository-objects.ps1` strips `appsettings*.json` files before the immutable artifact payload is zipped (`scripts/omp/build-repository-objects.ps1:569-576`, `Remove-RuntimeConfigurationFilesFromFolder`), and the MSI is built from the GitHub release zip, not the OMP artifact. The `appsettings.json` in the MSI comes from the operator's framework-dependent publish output for that exact release tag. Site-specific values therefore belong in `appsettings.json` overlays, never in the public source tree.

### Required Windows Installer behaviour

| Category | First install | Upgrade and repair | Uninstall |
| --- | --- | --- | --- |
| `admin-created` | The MSI never installs these files because they are absent from the zip. If one already exists, leave it untouched. | Never overwrite, repair over, or delete it. Windows Installer does not remove files it did not install. | Leave the files and every non-empty directory containing them. Do not use `RemoveFile` or `RemoveFolderEx` wildcards on `INSTALLFOLDER`. Ordinary directory cleanup may remove only directories that are empty. |
| `shipped-editable` | Install the zip copy when no file exists. If a manual publish deployment already left a file at this path, keep that existing file rather than replacing it. | Keep the existing file, whether edited or not. Repair may restore a file the administrator has deleted, but must not overwrite an existing one. An early major-upgrade removal must not delete it before the new product is laid down. | Keep the file. Do not remove it as an application-owned file, and do not remove a non-empty parent directory. |

For each `shipped-editable` exact-path entry, the build script authors a **separate WiX v5 `Component`** with a stable component identity across releases, its `File` as the explicit key path, and `Permanent="yes" NeverOverwrite="yes"` on the component. WiX defines `NeverOverwrite` to skip installing or reinstalling a component when its key-path file already exists while still registering the product as a client; this also covers a first MSI install over a manual publish deployment. `Permanent` prevents component removal during uninstall. Both attributes are necessary: `NeverOverwrite` alone does not protect the file when the old product is removed, and `Permanent` alone does not stop a new installation from overwriting it.

This is particularly important with WiX `MajorUpgrade`'s default `Schedule="afterInstallValidate"`: `RemoveExistingProducts` then removes the old product before installing the new one. The permanent old component must survive that removal so that the new component encounters and preserves the existing file. Keep the default early schedule; do not attempt to solve this by moving removal later, which imposes stricter component-reference rules. See the WiX [`Component`](https://wixtoolset.org/docs/schema/wxs/component/) and [`MajorUpgrade`](https://wixtoolset.org/docs/schema/wxs/majorupgrade/) references.

The preservation rule deliberately means that even an unedited `web.config` or `appsettings.json` is not automatically refreshed by an MSI upgrade. After each upgrade, the administrator must compare these files with the new release and merge required product changes manually. In particular:

- `appsettings.json` defaults can move; new top-level or `ODVGateway:` keys may need merging (`README.md:357-366`).
- `web.config` request-filtering limits and stdout logging flags may change.
- Deployment-specific `Content-Security-Policy`, `Referrer-Policy` and other response headers must be owned by the gateway alone; do not add them to `web.config`.

### Administrator rules and the extraction comparison

- Edit in place only the two exact `shipped-editable` paths above. Never edit another shipped application file.
- Back up `web.config`, `appsettings.json` and every deployment-created file under `logs/` before an upgrade. Uninstall is intentionally not a way to remove this deployment-owned data. (`appsettings.Development.json` is overwritten by an upgrade like any other application file; re-apply development values afterwards when they are needed.)
- **No zip file is excluded from the MSI.** The later `msiexec /a` administrative-extraction versus zip byte-comparison must still find every zip file, including `web.config`, `appsettings.json`, `appsettings.Development.json`, and all sample templates. `NeverOverwrite` affects installation over an existing key-path file; it does not remove source files from the administrative image. Therefore the comparison needs no exclusions or special cases.
- When the build ran with `-Sign`, the only files whose bytes are allowed to differ from the zip are the ones in `ODVGateway-<version>.signed-files.json` with `status` `signed` (today `ODVGateway.dll` and `ODVGateway.exe`). For those, the extracted SHA-256 must equal `sha256After`. Any other difference fails the extraction test.

## Install, upgrade, uninstall

The MSI installs per machine for 64-bit Windows and normally requires an elevated Administrator command prompt. Its default destination is `ODVGateway` under the 64-bit Program Files directory; `INSTALLFOLDER` overrides it.

For an interactive installation, double-click the MSI or run:

```powershell
msiexec /i .\ODVGateway-X.Y.Z.msi
```

For a silent installation with a verbose log:

```powershell
msiexec /i .\ODVGateway-X.Y.Z.msi INSTALLFOLDER="C:\Program Files\ODVGateway" /qn /norestart /l*v install.log
```

To upgrade, install a newer MSI in the same way. The shared upgrade code `B3C1FF26-5A1B-4D37-B106-A3058CF7ECB0` and WiX `MajorUpgrade` remove the old product version and install the new payload; no separate uninstall is needed. `AllowSameVersionUpgrades="yes"` also makes a separately rebuilt MSI of the same version replace the registered product instead of leaving two side-by-side registrations. The resulting inclusive same-version Upgrade row is the intentional case covered by ICE61, so the project suppresses that single ICE warning; downgrade detection remains enabled. Back up and review deployment-owned files first as described in [Administrator-edited files](#administrator-edited-files). In particular, the preserved `web.config` and `appsettings.json` must be compared with the new release and merged manually when product changes require it.

A downgrade is refused by Windows Installer with `A newer version of ODVGateway is already installed. Uninstall it before installing this version.` Do not treat a downgrade as an in-place upgrade. If a rollback is deliberately required, uninstall the newer version first, verify that the administrator-owned files listed above remain intact, and then install the older MSI.

Uninstall through **Settings > Apps > Installed apps**. From a command line, uninstall by the registered ProductCode, not by an MSI file: `ProductCode` is `'*'` in the WiX project, so every build gets a fresh product identity and a rebuilt MSI of the same version does not share the installed product's identity. Read the registered ProductCode from the Uninstall registry key by DisplayName and pass it to `msiexec /x`:

```powershell
$product = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' |
    Where-Object { $_.DisplayName -eq 'ODVGateway' }
msiexec /x $product.PSChildName
```

Add `/qn /norestart` for silent uninstall. Administrator-created and shipped-editable files intentionally survive both upgrade and uninstall; see [Administrator-edited files](#administrator-edited-files) for the exact preservation rules and backup guidance.

The MSI installs only the static ODVGateway application. It does **not** create or configure an IIS site, application, or application pool. IIS setup remains a separate step that the operator performs in their own deployment tooling. The standalone publish output also does not include the OpenDocViewer `dist/` folder; point `ODVGateway:openDocViewerDistPath` at the sibling checkout or a deployment-local copy and, where the topology is final, set `ODVGateway:requireExplicitOpenDocViewerDistPath: true` so the sibling probe is disabled (`README.md:191-198`).

## Signature

Signing and publication happen only on the operator's machine, never in GitHub Actions. Configure and authenticate the external signing helper as described by that helper; no signing configuration, credentials, account names, or endpoint names are stored in this repository.

`scripts/publish-standalone-installer.ps1` performs the complete publication flow for an **existing** release tag:

1. Read the release and refuse a missing tag or a duplicate MSI asset name. `-Clobber` explicitly permits replacement of an existing MSI asset.
2. Download `ODVGateway-<tag>.zip` with `gh release download` and print its SHA-256. The operator must check that hash against the expected release-asset digest before trusting the input.
3. Build the MSI with `-Sign -RequireSignature` and verify that `Get-AuthenticodeSignature` reports `Valid`. An unsigned or otherwise invalid MSI refuses the run with a non-zero exit and no upload.
4. Only after verification, attach the MSI with `gh release upload`, guarded by `ShouldProcess`. Print the final MSI SHA-256.

The script never creates a tag or release and never creates or edits release notes. Rehearse the complete download, build, signing and verification with `-WhatIf`; only the upload is skipped:

```powershell
pwsh -NoProfile -NonInteractive -File .\scripts\publish-standalone-installer.ps1 -Tag vX.Y.Z -WhatIf
pwsh -NoProfile -NonInteractive -File .\scripts\publish-standalone-installer.ps1 -Tag vX.Y.Z
```

`-SkipSign` is a test-only switch for proving the unsigned-MSI refusal path; it is not a publication option. The dedicated signature test builds and signs through the same required-signature path, verifies the MSI signer and trusted-timestamp subjects, requires the extracted `ODVGateway.dll` and `ODVGateway.exe` to also be `Valid`, then flips one bit in a copy of the MSI and inside the signed content of a copy of `ODVGateway.dll`; both copies must no longer be `Valid`:

```powershell
pwsh -NoProfile -NonInteractive -File .\scripts\test-standalone-installer-signature.ps1 -Tag vX.Y.Z
```

The test exits `0` when the originals are `Valid` and the tampered copies have a different status. Exit `1` means an unexpected build or test error. Exit `2` means signing failed or a signature assertion failed. Exit `3` means **signing not configured - signature test NOT run** because the helper is missing or reports unresolved configuration. `-MsiPath` can test an existing MSI already signed by the build script.

`scripts/test-standalone-installer.ps1` exercises the build pipeline's other contracts. In `Extract` mode it runs `msiexec /a` on a built MSI and SHA-256-compares every extracted file with the input zip; when the MSI was signed, the only allowed differences are the files listed in `ODVGateway-<version>.signed-files.json` with `status: signed` (whose extracted hash must equal `sha256After`). In `Upgrade` mode it installs the MSI as `N`, then `N+1`, then runs a repair and an uninstall, and checks that every administrator file (shipped-editable and admin-created) survives the upgrade and uninstall while every non-administrator file is removed. The upgrade test requires an elevated PowerShell 7 session; without elevation it exits `10` (and never tries to elevate itself). When a related product is already registered, it exits `11` without any MSI transaction. Exit codes `12`, `13` and `14` flag a missing signed-files manifest, a manifest whose bytes do not equal `sha256After`, and any extract difference outside the signed-files list respectively:

These tests stop `msiexec` after 15 minutes and report its command line and log path. `msiexec` can otherwise wait for ever: it shows a modal help dialog, despite `/qn`, when it cannot parse its command line. After an upgrade test, the cleanup waits for Windows Installer and uninstalls every related product that the run added, including one whose installation timed out. The functions are in `scripts/standalone-installer-msiexec.ps1`.

```powershell
pwsh -NoProfile -NonInteractive -File .\scripts\test-standalone-installer.ps1 -Mode Extract -MsiPath .\ODVGateway-X.Y.Z.msi -PublishZip .\ODVGateway-vX.Y.Z.zip
pwsh -NoProfile -NonInteractive -File .\scripts\test-standalone-installer.ps1 -Mode Upgrade
```

`scripts/test-omp-artifact-unchanged.ps1` proves that an OMP artifact built from this campaign's base commit and from `HEAD` has the same registered content hash and payload entries, and that no signing call is reachable from `build-omp-objects.ps1` or `scripts/omp/`. It runs without elevation; the only thing it touches on the host is two fresh git worktrees under the configured scratch directory, which are removed at the end:

```powershell
pwsh -NoProfile -NonInteractive -File .\scripts\test-omp-artifact-unchanged.ps1
```

To inspect an MSI manually, use either its **Properties > Digital Signatures** details or PowerShell:

```powershell
Get-AuthenticodeSignature -LiteralPath .\ODVGateway-X.Y.Z.msi | Format-List Status, StatusMessage, SignerCertificate, TimeStamperCertificate
Get-FileHash -LiteralPath .\ODVGateway-X.Y.Z.msi -Algorithm SHA256
```

### What the signature does and does not prove

A `Valid` Authenticode status with a trusted timestamp proves that the **MSI package bytes** have not changed since they were signed by the holder of the signing certificate, and that the signature was timestamped by the displayed timestamp authority. It gives installers and operators a package-integrity and signer-identity check.

It does **not** sign each file unpacked from the MSI. The installed static files carry no Authenticode signature of their own, so after installation the MSI signature does not protect them against later modification. Deployment ownership, filesystem permissions, and the administrator-file preservation and review rules remain necessary.

It also does **not** vouch for the distribution zip's source, build process, or release workflow. The operator's check of the downloaded zip SHA-256 against the expected release-asset digest is a separate input-integrity check; signing the resulting MSI cannot add provenance beyond that check.
