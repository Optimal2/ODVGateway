<#
.SYNOPSIS
    Tests for scripts/build-standalone-installer.ps1 and the matching WiX project.

.DESCRIPTION
    Runs without elevation and stays inside the time budget of the
    scripts/local-ci.ps1 Pester step. The cases:

    1. Version parsing: the script's own Assert-MsiVersion accepts three-part
       numeric versions inside the Windows Installer limits and rejects malformed
       values and out-of-range parts.
    2. Build and admin-extract a synthetic MSI: a small synthetic publish zip
       (three shipped-editable files, a subdirectory, a deterministic binary,
       a couple of ordinary text files) is built into ODVGateway-<version>.msi,
       the MSI is extracted through msiexec /a, and every extracted file is
       compared with the zip files by relative path and SHA-256.
    3. Built MSI exists and prints the input zip and MSI SHA-256.
    4. Missing payload signing helper: -Sign with a -PayloadSignScript path
       that does not exist fails with a clear error and produces no MSI.
    5. Default-output -Sign in a fresh process: -Sign with the default
       output directory (no -OutputDirectory) runs the payload helper as a
       child pwsh process. The run directory contains an apostrophe, which
       the old script-block-text invocation could not quote, and the mock
       payload helper sets no exit code in the caller's session, which the
       old in-process invocation misread under StrictMode.

    Every WiX-driven case probes the SDK restore first and is skipped with a
    clear reason when the build host cannot reach NuGet; a missing WiX SDK
    must not be reported as a passed assertion.
#>

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'BuildStandaloneInstaller.TestHelpers.ps1')
    $bsiRestoreProbe = Test-BsiWixSdkRestorable
}

Describe 'Build standalone installer' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'BuildStandaloneInstaller.TestHelpers.ps1')
        $bsiRestoreProbe = Test-BsiWixSdkRestorable
    }

    It 'Assert-MsiVersion accepts every legal three-part version' -ForEach @(
        @{ Value = '0.0.0' }
        @{ Value = '0.1.46' }
        @{ Value = '255.255.65535' }
    ) {
        { Invoke-BsiScriptFunction -FunctionName 'Assert-MsiVersion' -Arguments @{ Value = $Value } } | Should -Not -Throw
    }

    It 'Assert-MsiVersion rejects malformed versions and out-of-range parts' -ForEach @(
        @{ Value = '' },
        @{ Value = '0.1' },
        @{ Value = '0.1.46.7' },
        @{ Value = 'a.b.c' },
        @{ Value = '256.0.0' },
        @{ Value = '0.256.0' },
        @{ Value = '0.0.65536' }
    ) {
        { Invoke-BsiScriptFunction -FunctionName 'Assert-MsiVersion' -Arguments @{ Value = $Value } } | Should -Throw
    }

    It 'builds an MSI from a synthetic zip and extracts a byte-identical payload' -Skip:(-not $bsiRestoreProbe.Restorable) {
        $runRoot = New-BsiRunDirectory -Label 'synthetic-build'
        try {
            $zip = New-SyntheticPublishZip -Destination $runRoot
            $buildOutput = Invoke-BsiBuildScript -PublishZip $zip -Version '0.1.46' -OutputDirectory (Join-Path $runRoot 'msi')
            $buildOutput.ExitCode | Should -Be 0 -Because $buildOutput.Output
            $buildOutput.Output | Should -Match 'Generated WiX payload:'
            $buildOutput.Output | Should -Match 'Input zip SHA-256:'
            $buildOutput.Output | Should -Match 'MSI SHA-256:'

            $msiPath = Join-Path $runRoot 'msi\ODVGateway-0.1.46.msi'
            Test-Path -LiteralPath $msiPath -PathType Leaf | Should -BeTrue

            $extractRoot = Join-Path $runRoot 'admin-image'
            $logPath = Join-Path $runRoot 'msiexec.log'
            $extractResult = Invoke-MsiexecAdminExtract -MsiPath $msiPath -TargetDirectory $extractRoot -LogPath $logPath
            $extractResult.ExitCode | Should -Be 0 -Because "msiexec /a failed; see $logPath"

            $payloadRoot = Get-BsiAdminImagePayloadRoot -TargetDirectory $extractRoot
            Test-Path -LiteralPath $payloadRoot -PathType Container | Should -BeTrue

            $expectedMap = Get-PayloadMap -PayloadRoot (Join-Path (Split-Path -Parent $zip) 'payload')
            $actualMap = Get-PayloadMap -PayloadRoot $payloadRoot
            $comparison = Compare-PayloadMaps -Expected $expectedMap -Actual $actualMap
            $comparison.ExpectedCount | Should -BeGreaterThan 0
            $comparison.ActualCount | Should -Be $comparison.ExpectedCount
            $comparison.Missing | Should -BeNullOrEmpty
            $comparison.Extra | Should -BeNullOrEmpty
            $comparison.Mismatching | Should -BeNullOrEmpty
            $comparison.Passed | Should -BeTrue
        }
        finally {
            if ($runRoot -and (Test-Path -LiteralPath $runRoot)) {
                Remove-Item -LiteralPath $runRoot -Recurse -Force
            }
        }
    }

    It '-Sign with a missing payload signing helper fails with a clear error and produces no MSI' -Skip:(-not $bsiRestoreProbe.Restorable) {
        $runRoot = New-BsiRunDirectory -Label 'missing-sign-script'
        try {
            $zip = New-SyntheticPublishZip -Destination $runRoot
            $outputDir = Join-Path $runRoot 'msi'
            $missingHelper = Join-Path $runRoot 'no-such-payload-sign.ps1'
            $result = Invoke-BsiBuildScript -PublishZip $zip -Version '0.1.46' -OutputDirectory $outputDir -ExtraParameters @{ Sign = $true; PayloadSignScript = $missingHelper }
            $result.ExitCode | Should -Not -Be 0
            $result.Output | Should -Match 'Payload signing helper was not found'
            Test-Path -LiteralPath (Join-Path $outputDir 'ODVGateway-0.1.46.msi') -PathType Leaf | Should -BeFalse
        }
        finally {
            if ($runRoot -and (Test-Path -LiteralPath $runRoot)) {
                Remove-Item -LiteralPath $runRoot -Recurse -Force
            }
        }
    }

    It '-Sign with the default output directory runs the payload helper as a child process' -Skip:(-not $bsiRestoreProbe.Restorable) {
        $runRoot = New-BsiRunDirectory -Label "default-output-o'brien"
        $defaultMsi = Join-Path $bsiRepoRoot 'artifacts\standalone-installer\ODVGateway-0.1.99.msi'
        $defaultManifest = Join-Path $bsiRepoRoot 'artifacts\standalone-installer\ODVGateway-0.1.99.signed-files.json'
        try {
            $zip = New-SyntheticPublishZip -Destination $runRoot
            # Mock payload helper: writes an empty signed-files manifest and
            # ends without setting any exit code in the caller's session, so
            # only a child-process invocation can report its result. The run
            # directory (and therefore the payload path) contains an
            # apostrophe, which the old script-block-text invocation could
            # not quote.
            $mockPayload = Join-Path $runRoot 'mock-payload-sign.ps1'
            @'
param(
    [string]$PayloadDirectory,
    [string]$SignScript,
    [string]$SignedListPath
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
'[]' | Set-Content -LiteralPath $SignedListPath -Encoding UTF8
'@ | Set-Content -LiteralPath $mockPayload -Encoding UTF8
            foreach ($leftover in @($defaultMsi, $defaultManifest)) {
                if (Test-Path -LiteralPath $leftover -PathType Leaf) {
                    Remove-Item -LiteralPath $leftover -Force
                }
            }
            # No -OutputDirectory: the build extracts its payload below the
            # default artifacts/standalone-installer directory, which the
            # payload guard must allow. The MSI signing helper path does not
            # exist on purpose, so the MSI side warns and stays unsigned.
            $result = Invoke-BsiBuildScript -PublishZip $zip -Version '0.1.99' -ExtraParameters @{ Sign = $true; PayloadSignScript = $mockPayload; SignScript = (Join-Path $runRoot 'no-such-sign.ps1') }
            $result.ExitCode | Should -Be 0 -Because $result.Output
            $result.Output | Should -Match 'Signing payload first-party binaries'
            Test-Path -LiteralPath $defaultMsi -PathType Leaf | Should -BeTrue
        }
        finally {
            foreach ($leftover in @($defaultMsi, $defaultManifest)) {
                if (Test-Path -LiteralPath $leftover -PathType Leaf) {
                    Remove-Item -LiteralPath $leftover -Force
                }
            }
            if ($runRoot -and (Test-Path -LiteralPath $runRoot)) {
                Remove-Item -LiteralPath $runRoot -Recurse -Force
            }
        }
    }
}
