# Standalone MSI installer - phase 3 evidence

This note summarises the four tests run against the standalone MSI installer
scripts, the OMP artifact proof, and the local CI gate after the phase-3
changes (`docs/STANDALONE-INSTALLER.md`, `scripts/test-standalone-installer.ps1`,
`scripts/test-standalone-installer-signature.ps1`,
`scripts/publish-standalone-installer.ps1`,
`scripts/test-omp-artifact-unchanged.ps1`, and the
`tests/scripts/standalone-installer-e2e/` Pester suite).

All file names are repository paths; no machine names, user names or
account names appear below.

## Test 1a - administrative extraction matches zip (unsigned)

Command:

```powershell
pwsh -NoProfile -NonInteractive -File scripts/test-standalone-installer.ps1 `
    -Mode Extract `
    -MsiPath artifacts/standalone-installer/ODVGateway-0.1.46.msi `
    -PublishZip ODVGateway-v0.1.46.zip
```

Summary output:

- Expected payload files: 12
- Extracted payload files: 12
- Missing files: 0
- Extra files: 0
- Mismatching files: 0
- Test result: `Administrative extraction matches zip (unsigned) - PASS`

Exit code: 0.

## Test 1b - elevated install, upgrade, repair, uninstall

Command (only meaningful when the session is elevated):

```powershell
pwsh -NoProfile -NonInteractive -File scripts/test-standalone-installer.ps1 -Mode Upgrade
```

Summary (six checks):

| Check | Result |
| --- | --- |
| Administrator test files created | PASS (4 files; missing=0; changed=0) |
| Upgrade preserves administrator files | PASS (4 files; missing=0; changed=0) |
| Repair preserves administrator files | PASS (4 files; missing=0; changed=0) |
| Uninstall preserves administrator files | PASS (4 files; missing=0; changed=0) |
| Uninstall removes all non-administrator files | PASS (remaining=0) |
| No related product remains after cleanup | PASS (count=0) |

Exit codes when not elevated: 10 (`-Mode Upgrade` was not run).
Exit code when a related product is already registered: 11.

## Test 2 - signature test

Command:

```powershell
pwsh -NoProfile -NonInteractive -File scripts/test-standalone-installer-signature.ps1 `
    -MsiPath artifacts/standalone-installer/ODVGateway-0.1.46.msi
```

Verified points:

- `Get-AuthenticodeSignature` reports `Valid` for the original MSI.
- The MSI's signer and timestamp certificate subjects are printed.
- `msiexec /a` extracts `ODVGateway.dll` and `ODVGateway.exe`; both report
  `Valid` with their signer and timestamp certificate subjects.
- A copy of the MSI with one bit flipped at offset 1024 (compound-file data
  sector) reports `HashMismatch` (no longer `Valid`).
- A copy of `ODVGateway.dll` with one bit flipped at offset 1024 reports
  `HashMismatch` (no longer `Valid`).

Final line: `PASS: original MSI signature is Valid; tampered copy is no
longer Valid`.

Exit codes: 0 (pass), 1 (unexpected error), 2 (assertion failed),
3 (signing not configured).

## Test 3 - publish operator script

Commands run with `-WhatIf` only:

```powershell
pwsh -NoProfile -NonInteractive -File scripts/publish-standalone-installer.ps1 `
    -Tag v0.1.46 -WhatIf `
    -SignScript ../OpenModulePlatform/scripts/deployment/sign-artifacts.ps1

pwsh -NoProfile -NonInteractive -File scripts/publish-standalone-installer.ps1 `
    -Tag v0.1.46 -WhatIf -SkipSign
```

Summary for the signed path:

- Release asset `ODVGateway-v0.1.46.zip` downloaded with `gh release download`;
  SHA-256 printed.
- Build script downloaded and signed the MSI; MSI signature status
  `Valid`; signer and timestamp certificate subjects printed.
- Upload step skipped by `ShouldProcess` (`-WhatIf`); final MSI SHA-256
  printed; no release asset was changed.

Summary for `-SkipSign`:

- Built unsigned MSI; signature status `NotSigned`; the script threw
  `REFUSING upload: MSI 'ODVGateway-0.1.46.msi' is unsigned or its
  signature is not Valid (actual status: NotSigned).`
- Exit code: 1.

## Test 4 - OMP artifact unchanged

Command:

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

- Base registered content hash: `4979b20f019f2434eb566c69a4856373e775dbcc433daec498e921680ecaccb6`
- Head registered content hash: `4979b20f019f2434eb566c69a4856373e775dbcc433daec498e921680ecaccb6`
- Base payload entries: 10
- Head payload entries: 10
- Missing / Extra / Mismatching: 0 / 0 / 0
- Signing reachable from `build-omp-objects.ps1` or `scripts/omp/`: no
- `OMP artifact unchanged test summary: registered content hash identical: True;
  payload entries identical: True; no signing reference reachable: True`

Exit code: 0.

## Local CI

Command:

```powershell
OMP_PLATFORM_ROOT=G:/wt/OpenModulePlatform pwsh -NoProfile -NonInteractive `
    -File scripts/local-ci.ps1 -SmokePort 5233
```

Steps:

1. `dotnet build` (Release) - PASS
2. `dotnet test tests/ODVGateway.Tests` - PASS
3. `scripts/smoke-test.ps1 -Port 5233` - PASS
4. `scripts/omp/validate-component-versions.ps1 -Strict` - PASS
5. `scripts/omp/run-script-tests.ps1` (canonical OMP Pester step,
   including the new `tests/scripts/standalone-installer-e2e/` suite) - PASS
   (131 tests passed, 0 failed, 1 skipped)

Final line: `LOCAL CI PASSED`. Exit code: 0.
