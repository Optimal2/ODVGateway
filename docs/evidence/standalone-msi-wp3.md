# Standalone MSI installer - review-fix evidence

This note records the verification runs for the independent-review fix round
(D1, F1-F12) on the standalone MSI installer scripts, regenerated from
commands that were actually run, verbatim, in fresh `pwsh` processes. All
file names are repository paths; machine-local paths are written as
`<scratch>` and the platform checkout as `<platform-checkout>`. The `Mode
Upgrade` test was not run here (the conductor runs the elevated test on the
operator machine afterwards).

## Test 1 - signed build with -Sign -RequireSignature, default output directory

Command:

```powershell
pwsh -NoProfile -NonInteractive -File scripts/build-standalone-installer.ps1 `
    -PublishZip <scratch>\ODVGateway-v0.1.46.zip -Version 0.1.46 `
    -Sign -RequireSignature `
    -SignScript <platform-checkout>\scripts\deployment\sign-artifacts.ps1
```

Summary output:

- Input zip SHA-256: `E2B657DEAE81214344AF7D7F3F1229B40BE4D3419276B8A0F42BBE5F83D6C797`
- Payload root: `artifacts/standalone-installer/.work-*/extracted` (below the
  default output directory; the payload guard allows it)
- First-party binary base names: `ODVGateway`; first-party files: 2
- Payload `ODVGateway.dll` and `ODVGateway.exe` signed through the external
  helper (its configuration stays outside this repository)
- Generated WiX payload: 12 files, 0 empty directories, 2 shipped-editable files
- MSI: `artifacts/standalone-installer/ODVGateway-0.1.46.msi`, 589824 bytes
- MSI SHA-256: `EB8D14F83BB38995455A34837BBF482E0F94B1AB20DCE35B12071D2A8A6B8ED6`
- Payload signing manifest: `artifacts/standalone-installer/ODVGateway-0.1.46.signed-files.json`

Exit code: 0.

## Test 2 - administrative extraction matches zip (signed)

Command:

```powershell
pwsh -NoProfile -NonInteractive -File scripts/test-standalone-installer.ps1 `
    -Mode Extract `
    -MsiPath artifacts/standalone-installer/ODVGateway-0.1.46.msi `
    -PublishZip <scratch>\ODVGateway-v0.1.46.zip
```

Summary output:

- Expected payload files: 12
- Extracted payload files: 12
- Missing files: 0
- Extra files: 0
- Mismatching files: 2 (`ODVGateway.dll`, `ODVGateway.exe` - exactly the two
  files listed as `signed` in the sibling manifest; both extracted hashes
  equal `sha256After`)
- `Only signed-files manifest bytes may differ` - PASS
- `Extracted signed bytes match sha256After` - PASS
- `Signed-files manifest matches observed differences` - PASS
- `Administrative extraction file set matches zip` - PASS

Exit code: 0.

## Test 3 - signature test

Command:

```powershell
pwsh -NoProfile -NonInteractive -File scripts/test-standalone-installer-signature.ps1 `
    -MsiPath artifacts/standalone-installer/ODVGateway-0.1.46.msi
```

Verified points:

- `Get-AuthenticodeSignature` reports `Valid` for the original MSI, with the
  signer and timestamp certificate subjects printed.
- A copy of the MSI with one bit flipped at offset 1024 (compound-file data
  sector) reports `HashMismatch` (no longer `Valid`).
- `msiexec /a` extracts `ODVGateway.dll` and `ODVGateway.exe`; both report
  `Valid` with their signer and timestamp certificate subjects.
- A copy of `ODVGateway.dll` with one bit flipped at offset 1024 reports
  `HashMismatch` (no longer `Valid`).

Final line: `PASS: original MSI signature is Valid; tampered copy is no
longer Valid`.

Exit code: 0.

Not-configured path with a mock sign script (the mock prints `Trusted
Signing is not configured` and exits 0):

```powershell
pwsh -NoProfile -NonInteractive -File scripts/test-standalone-installer-signature.ps1 `
    -PublishZip <scratch>\ODVGateway-v0.1.46.zip `
    -SignScript <scratch>\mock-notconfigured-sign.ps1 `
    -OutputDirectory <scratch>\sign-notconfigured-test
```

The payload helper exits 3, the build maps it to
`StandaloneInstallerSigningNotConfigured`, and the signature test prints
`Signing not configured - signature test NOT run.`

Exit code: 3.

Exit codes: 0 (pass), 1 (unexpected error), 2 (assertion failed),
3 (signing not configured).

## Test 4 - publish operator script

Commands run with `-WhatIf` only (the upload is skipped by `ShouldProcess`):

```powershell
pwsh -NoProfile -NonInteractive -File scripts/publish-standalone-installer.ps1 `
    -Tag v0.1.46 -WhatIf
```

```powershell
pwsh -NoProfile -NonInteractive -File scripts/publish-standalone-installer.ps1 `
    -Tag v0.1.46 -WhatIf -SkipSign
```

Summary for the signed path:

- Release asset `ODVGateway-v0.1.46.zip` downloaded with `gh release download`;
  SHA-256 `E2B657DEAE81214344AF7D7F3F1229B40BE4D3419276B8A0F42BBE5F83D6C797`.
- Build script downloaded and signed the payload and the MSI; MSI signature
  status `Valid`; signer and timestamp certificate subjects printed.
- Upload step skipped by `ShouldProcess` (`-WhatIf`); final MSI SHA-256
  printed; no release asset was changed.

Exit code: 0.

Summary for `-SkipSign`:

- Built unsigned MSI; signature status `NotSigned`; the script threw
  `REFUSING upload: MSI 'ODVGateway-0.1.46.msi' is unsigned or its
  signature is not Valid (actual status: NotSigned).`

Exit code: 1.

## Test 5 - OMP artifact unchanged

Command (`OMP_PLATFORM_ROOT` set to `<platform-checkout>`):

```powershell
pwsh -NoProfile -NonInteractive -File scripts/test-omp-artifact-unchanged.ps1 `
    -BaseCommit 2e39688
```

Both base and head worktrees were built through
`scripts/omp/build-repository-objects.ps1 -BuildArtifacts -ComponentKey
odvgateway-web`. The OMP artifact path was not modified; the test
extracts `payload/artifact.zip` and compares the registered content hash
(directory hash, ordinal path ordering) and payload entries.

Result:

- OMP checkout: `<platform-checkout>`, commit
  `8bc56b490d51653f9d6807f3c90eac44a5c459a4`
- Base registered content hash: `4979b20f019f2434eb566c69a4856373e775dbcc433daec498e921680ecaccb6`
- Head registered content hash: `4979b20f019f2434eb566c69a4856373e775dbcc433daec498e921680ecaccb6`
- Base payload entries: 10
- Head payload entries: 10
- Missing / Extra / Mismatching: 0 / 0 / 0
- Signing reachable from `build-omp-objects.ps1` or `scripts/omp/`: no
- `OMP artifact unchanged test summary: registered content hash identical: True;
  payload entries identical: True; no signing reference reachable: True`

Exit code: 0. The created worktrees were removed with
`git worktree remove --force` (no leftover entries in `git worktree list`).

## Local CI

Command (`OMP_PLATFORM_ROOT` set to `<platform-checkout>`):

```powershell
pwsh -NoProfile -NonInteractive -File scripts/local-ci.ps1 -SmokePort 5234
```

Steps:

1. `dotnet build` (Release) - PASS
2. `dotnet test tests/ODVGateway.Tests` (215 tests) - PASS
3. `scripts/smoke-test.ps1 -Port 5234` - PASS (10/10 required checks)
4. `scripts/omp/validate-component-versions.ps1 -Strict` - PASS
5. `scripts/omp/run-script-tests.ps1` (canonical OMP Pester step,
   including the new `tests/scripts/omp-artifact-unchanged/` suite) - PASS
   (146 tests passed, 0 failed, 1 skipped: the pre-existing 8.3 short-name
   case, skipped because the volume does not generate 8.3 names)

Final line: `LOCAL CI PASSED`. Exit code: 0.
