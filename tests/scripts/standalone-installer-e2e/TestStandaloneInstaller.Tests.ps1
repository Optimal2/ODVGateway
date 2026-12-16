<#
.SYNOPSIS
    End-to-end tests for scripts/test-standalone-installer.ps1.

.DESCRIPTION
    Runs without elevation and stays inside the time budget of the
    scripts/local-ci.ps1 Pester step. The cases:

    1. Build a synthetic MSI from a synthetic publish zip and exercise the
       Extract path of scripts/test-standalone-installer.ps1. The extraction
       comparison must pass with every file byte-identical to the zip and the
       related-product precheck must not be triggered (the test does not
       touch a real install).

    Every WiX-driven case probes the SDK restore first and is skipped with a
    clear reason when the build host cannot reach NuGet; a missing WiX SDK
    must not be reported as a passed assertion.
#>

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'TestStandaloneInstaller.TestHelpers.ps1')
    $tsiRestoreProbe = Test-TsiWixSdkRestorable
}

Describe 'test-standalone-installer.ps1 extraction' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'TestStandaloneInstaller.TestHelpers.ps1')
        $tsiRestoreProbe = Test-TsiWixSdkRestorable
    }

    It 'Extract mode reports the built MSI matches the zip byte-for-byte' -Skip:(-not $tsiRestoreProbe.Restorable) {
        $runRoot = New-TsiRunDirectory -Label 'synthetic-extract'
        try {
            $zip = New-TsiSyntheticPublishZip -Destination $runRoot
            $buildOutput = Invoke-TsiBuildScript -PublishZip $zip -Version '0.1.46' -OutputDirectory (Join-Path $runRoot 'msi')
            $buildOutput.ExitCode | Should -Be 0 -Because $buildOutput.Output
            $msiPath = Join-Path $runRoot 'msi\ODVGateway-0.1.46.msi'
            Test-Path -LiteralPath $msiPath -PathType Leaf | Should -BeTrue

            $extractOutput = Invoke-TsiExtractTest -MsiPath $msiPath -PublishZip $zip -OutputDirectory (Join-Path $runRoot 'extract')
            $extractOutput.ExitCode | Should -Be 0 -Because $extractOutput.Output
            $extractOutput.Output | Should -Match 'Administrative extraction matches zip \(unsigned\)'
            $extractOutput.Output | Should -Match 'Expected payload files:'
            $extractOutput.Output | Should -Match 'PASS:'
        }
        finally {
            if ($runRoot -and (Test-Path -LiteralPath $runRoot)) {
                Remove-Item -LiteralPath $runRoot -Recurse -Force
            }
        }
    }
}
