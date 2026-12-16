<#
.SYNOPSIS
    Tests for the signing-reachability grep in scripts/test-omp-artifact-unchanged.ps1.

.DESCRIPTION
    Exercises Test-OmpSigningReachable against fake repository roots so the
    negative cases never touch the real build-omp-objects.ps1 or
    scripts/omp/. Every pattern group must catch a synthetic OMP-path file
    that references the signing helper, and a clean OMP path must report no
    findings. The suite runs without elevation and needs no build output.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'OmpArtifactUnchanged.TestHelpers.ps1')
    . (Get-OmpCheckFunction -Name 'Test-OmpSigningReachable')
    $script:WorkRoots = @()
}

AfterAll {
    foreach ($root in $script:WorkRoots) {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'OMP signing-reachability grep' {
    It 'Flags a synthetic OMP-path file referencing <Pattern>' -ForEach @(
        @{ Pattern = 'sign-artifacts.ps1'; Snippet = '& (Join-Path $root "sign-artifacts.ps1") -Path $payload' }
        @{ Pattern = 'sign-standalone-payload.ps1'; Snippet = '& (Join-Path $repoRoot "scripts/sign-standalone-payload.ps1") -PayloadDirectory $payload' }
        @{ Pattern = 'signtool'; Snippet = '& signtool.exe sign /fd SHA256 /tr http://timestamp.acs.microsoft.com $file' }
        @{ Pattern = 'Get-AuthenticodeSignature'; Snippet = '$status = (Get-AuthenticodeSignature -LiteralPath $file).Status' }
        @{ Pattern = 'Set-AuthenticodeSignature'; Snippet = 'Set-AuthenticodeSignature -FilePath $file -Certificate $cert | Out-Null' }
        @{ Pattern = 'signing helper reference'; Snippet = '# Invoke the external signing helper for this component.' }
        @{ Pattern = 'Trusted Signing'; Snippet = "# Trusted Signing configuration lives outside the repository." }
        @{ Pattern = 'generic signing call'; Snippet = '# Remember to sign the finished package before publishing.' }
    ) {
        $repo = New-OmpCheckRepo
        $script:WorkRoots += $repo
        $Snippet | Set-Content -LiteralPath (Join-Path $repo 'scripts/omp/probe.ps1') -Encoding UTF8

        $findings = @(Test-OmpSigningReachable -RepositoryPath $repo)

        @($findings | Where-Object { $_.Pattern -eq $Pattern }).Count | Should -BeGreaterThan 0
    }

    It 'Flags a signing reference directly in build-omp-objects.ps1' {
        $repo = New-OmpCheckRepo
        $script:WorkRoots += $repo
        '& signtool.exe sign /fd SHA256 $file' | Add-Content -LiteralPath (Join-Path $repo 'build-omp-objects.ps1') -Encoding UTF8

        $findings = @(Test-OmpSigningReachable -RepositoryPath $repo)

        $findings.Count | Should -BeGreaterThan 0
        @($findings | Where-Object { $_.Pattern -eq 'signtool' }).Count | Should -BeGreaterThan 0
    }

    It 'Reports no findings for a clean OMP path' {
        $repo = New-OmpCheckRepo
        $script:WorkRoots += $repo
        "Write-Host 'Packing the component payload.'" | Set-Content -LiteralPath (Join-Path $repo 'scripts/omp/pack.ps1') -Encoding UTF8

        $findings = @(Test-OmpSigningReachable -RepositoryPath $repo)

        $findings | Should -BeNullOrEmpty
    }
}
