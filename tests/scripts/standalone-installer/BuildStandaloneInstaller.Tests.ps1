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
    4. Missing payload signing helper: -Sign without the WP2 helper fails with
       a clear error and produces no MSI.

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

    It '-Sign without the WP2 payload signing helper fails with a clear error and produces no MSI' -Skip:(-not $bsiRestoreProbe.Restorable) {
        $runRoot = New-BsiRunDirectory -Label 'missing-sign-script'
        try {
            $zip = New-SyntheticPublishZip -Destination $runRoot
            $outputDir = Join-Path $runRoot 'msi'
            $originalScript = Join-Path (Split-Path -Parent $bsiBuildScript) 'sign-standalone-payload.ps1'
            $renamed = $null
            if (Test-Path -LiteralPath $originalScript -PathType Leaf) {
                $renamed = $originalScript + '.bsi-test-hidden'
                Move-Item -LiteralPath $originalScript -Destination $renamed -Force
            }
            try {
                $result = Invoke-BsiBuildScript -PublishZip $zip -Version '0.1.46' -OutputDirectory $outputDir -ExtraParameters @{ Sign = $true }
                $result.ExitCode | Should -Not -Be 0
                $result.Output | Should -Match 'Payload signing helper was not found'
                Test-Path -LiteralPath (Join-Path $outputDir 'ODVGateway-0.1.46.msi') -PathType Leaf | Should -BeFalse
            }
            finally {
                if ($renamed -and (Test-Path -LiteralPath $renamed -PathType Leaf)) {
                    Move-Item -LiteralPath $renamed -Destination $originalScript -Force
                }
            }
        }
        finally {
            if ($runRoot -and (Test-Path -LiteralPath $runRoot)) {
                Remove-Item -LiteralPath $runRoot -Recurse -Force
            }
        }
    }
}
