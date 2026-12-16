BeforeAll {
    . (Join-Path $PSScriptRoot 'StandalonePayloadSigning.TestHelpers.ps1')
    $script:SignScript = Get-SigningScriptPath
    $script:RepoRoot = Get-SigningRepoRoot
    . (Get-SigningScriptFunction -Name 'Get-FirstPartyBinaryBaseNames')
    . (Get-SigningScriptFunction -Name 'Assert-PayloadDirectoryAllowed')
    $script:SignedSource = Get-SigningFixtureSource
    $script:WorkRoots = @()
}

AfterAll {
    foreach ($root in $script:WorkRoots) {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
    Remove-Item Env:\SIGN_MOCK_LOG -ErrorAction SilentlyContinue
}

Describe 'Standalone payload first-party discovery' {
    It 'Derives base names from AssemblyName with project-name fallback' {
        $work = Join-Path ([System.IO.Path]::GetTempPath()) ('odvgw-signnames-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        $script:WorkRoots += $work
        '<Project><PropertyGroup><AssemblyName>Foo.Bar</AssemblyName></PropertyGroup></Project>' |
            Set-Content -LiteralPath (Join-Path $work 'a.csproj') -Encoding UTF8
        '<Project><PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup></Project>' |
            Set-Content -LiteralPath (Join-Path $work 'b.csproj') -Encoding UTF8

        $names = @(Get-FirstPartyBinaryBaseNames -SrcRoot $work)

        $names | Should -Contain 'Foo.Bar'
        $names | Should -Contain 'b'
        $names | Should -HaveCount 2
    }

    It 'Finds ODVGateway in the real repository sources' {
        $names = @(Get-FirstPartyBinaryBaseNames -SrcRoot (Join-Path $script:RepoRoot 'src'))

        $names | Should -Contain 'ODVGateway'
    }
}

Describe 'Standalone payload refused directories' {
    BeforeAll {
        # A fake repository root: the refused folders may not exist in the
        # real checkout (artifacts/, publish/ are git-ignored build output),
        # and the tests must not create them there.
        $fakeRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('odvgw-signroot-' + [guid]::NewGuid().ToString('N'))
        foreach ($relative in @('src/ODVGateway', 'publish', 'artifacts/omp-objects/build', 'artifacts/archive/pkg', 'artifacts/standalone-installer/.work-abc/extracted', 'payload')) {
            New-Item -ItemType Directory -Path (Join-Path $fakeRoot $relative) -Force | Out-Null
        }
        $script:FakeRepoRoot = $fakeRoot
        $script:WorkRoots += $fakeRoot
    }

    It 'Refuses <Case>' -ForEach @(
        @{ Case = 'src'; Relative = 'src' }
        @{ Case = 'src nested'; Relative = 'src/ODVGateway' }
        @{ Case = 'publish'; Relative = 'publish' }
        @{ Case = 'OMP objects'; Relative = 'artifacts/omp-objects' }
        @{ Case = 'OMP objects nested'; Relative = 'artifacts/omp-objects/build' }
        @{ Case = 'OMP archive'; Relative = 'artifacts/archive' }
        @{ Case = 'OMP archive nested'; Relative = 'artifacts/archive/pkg' }
        @{ Case = 'artifacts root'; Relative = 'artifacts' }
        @{ Case = 'payload'; Relative = 'payload' }
    ) {
        $candidate = Join-Path $script:FakeRepoRoot $Relative

        { Assert-PayloadDirectoryAllowed -CandidateDirectory $candidate -RepositoryRoot $script:FakeRepoRoot } |
            Should -Throw -ExpectedMessage '*refused*'
    }

    It 'Allows the standalone installer extraction directory' {
        $candidate = Join-Path $script:FakeRepoRoot 'artifacts/standalone-installer/.work-abc/extracted'

        $resolved = Assert-PayloadDirectoryAllowed -CandidateDirectory $candidate -RepositoryRoot $script:FakeRepoRoot

        $resolved | Should -Be ([System.IO.Path]::GetFullPath($candidate).TrimEnd('\', '/'))
    }

    It 'Refuses a missing directory' {
        $candidate = Join-Path ([System.IO.Path]::GetTempPath()) ('odvgw-signmissing-' + [guid]::NewGuid().ToString('N'))

        { Assert-PayloadDirectoryAllowed -CandidateDirectory $candidate -RepositoryRoot $script:RepoRoot } |
            Should -Throw -ExpectedMessage '*not found*'
    }

    It 'Allows a directory outside the repository' {
        $work = Join-Path ([System.IO.Path]::GetTempPath()) ('odvgw-signallowed-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        $script:WorkRoots += $work

        $resolved = Assert-PayloadDirectoryAllowed -CandidateDirectory $work -RepositoryRoot $script:RepoRoot

        $resolved | Should -Be ([System.IO.Path]::GetFullPath($work).TrimEnd('\', '/'))
    }
}

Describe 'Standalone payload signing run' {
    BeforeEach {
        $work = Join-Path ([System.IO.Path]::GetTempPath()) ('odvgw-signrun-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        $script:WorkRoots += $work
        $script:Work = $work
        $env:SIGN_MOCK_LOG = Join-Path $work 'calls.log'
    }

    It 'Signs only payload-root first-party files and leaves everything else identical' {
        $payload = Join-Path $script:Work 'payload'
        $fixture = New-SigningPayloadFixture -PayloadDirectory $payload -SignedSource $script:SignedSource
        $mock = Join-Path $script:Work 'mock-sign.ps1'
        Write-MockSignScript -Path $mock -Mode RecordOnly -LogPath $env:SIGN_MOCK_LOG
        $listPath = Join-Path $script:Work 'signed.json'

        $result = Invoke-SigningScriptFresh -ScriptPath $script:SignScript -PayloadDirectory $payload -SignScript $mock -SignedListPath $listPath

        $result.ExitCode | Should -Be 0 -Because $result.Output
        $calls = @(Get-Content -LiteralPath $env:SIGN_MOCK_LOG)
        $calls | Should -HaveCount $fixture.RootFirstParty.Count
        foreach ($file in $fixture.RootFirstParty) {
            $calls | Should -Contain "$file|$([System.IO.Path]::GetFileName($file))"
        }
        foreach ($file in @($fixture.NestedFirstParty + $fixture.ThirdParty)) {
            (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash | Should -Be $fixture.Hashes[$file]
        }
        $entries = @(Get-Content -LiteralPath $listPath -Raw | ConvertFrom-Json)
        $entries | Should -HaveCount $fixture.RootFirstParty.Count
        foreach ($entry in $entries) {
            $entry.status | Should -Be 'signed'
            $entry.PSObject.Properties.Name | Should -Contain 'relativePath'
            $entry.PSObject.Properties.Name | Should -Contain 'sha256Before'
            $entry.PSObject.Properties.Name | Should -Contain 'sha256After'
            $full = Join-Path $payload ($entry.relativePath.Replace('/', '\'))
            (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash | Should -Be $entry.sha256After
        }
        $relativePaths = @($entries | ForEach-Object { $_.relativePath } | Sort-Object)
        $relativePaths -join ';' | Should -Be 'ODVGateway.dll;ODVGateway.exe'
    }

    It 'Fails when no first-party binary is found' {
        $payload = Join-Path $script:Work 'payload'
        New-Item -ItemType Directory -Path $payload -Force | Out-Null
        'noise' | Set-Content -LiteralPath (Join-Path $payload 'ThirdParty.dll') -Encoding UTF8
        $mock = Join-Path $script:Work 'mock-sign.ps1'
        Write-MockSignScript -Path $mock -Mode RecordOnly -LogPath $env:SIGN_MOCK_LOG

        $result = Invoke-SigningScriptFresh -ScriptPath $script:SignScript -PayloadDirectory $payload -SignScript $mock

        $result.ExitCode | Should -Be 1 -Because $result.Output
        $result.Output | Should -Match 'first-party'
    }

    It 'Reports not-configured with a warning and unchanged files' {
        $payload = Join-Path $script:Work 'payload'
        $fixture = New-SigningPayloadFixture -PayloadDirectory $payload -SignedSource $script:SignedSource
        $mock = Join-Path $script:Work 'mock-sign.ps1'
        Write-MockSignScript -Path $mock -Mode NotConfigured
        $listPath = Join-Path $script:Work 'signed.json'

        $result = Invoke-SigningScriptFresh -ScriptPath $script:SignScript -PayloadDirectory $payload -SignScript $mock -SignedListPath $listPath

        $result.ExitCode | Should -Be 0 -Because $result.Output
        $result.Output | Should -Match 'not configured'
        foreach ($file in @($fixture.FirstParty + $fixture.ThirdParty)) {
            (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash | Should -Be $fixture.Hashes[$file]
        }
        $entries = @(Get-Content -LiteralPath $listPath -Raw | ConvertFrom-Json)
        $entries | Should -HaveCount $fixture.RootFirstParty.Count
        foreach ($entry in $entries) {
            $entry.status | Should -Be 'not-configured'
            $entry.sha256Before | Should -Be $entry.sha256After
        }
    }

    It 'Exits 3 for not-configured with RequireSignature' {
        $payload = Join-Path $script:Work 'payload'
        $null = New-SigningPayloadFixture -PayloadDirectory $payload -SignedSource $script:SignedSource
        $mock = Join-Path $script:Work 'mock-sign.ps1'
        Write-MockSignScript -Path $mock -Mode NotConfigured

        $result = Invoke-SigningScriptFresh -ScriptPath $script:SignScript -PayloadDirectory $payload -SignScript $mock -RequireSignature

        $result.ExitCode | Should -Be 3 -Because $result.Output
        $result.Output | Should -Match 'not configured'
    }

    It 'Warns on a missing helper and exits 3 for it with RequireSignature' {
        $payload = Join-Path $script:Work 'payload'
        $fixture = New-SigningPayloadFixture -PayloadDirectory $payload -SignedSource $script:SignedSource
        $missing = Join-Path $script:Work 'no-such-sign.ps1'
        $listPath = Join-Path $script:Work 'signed.json'

        $result = Invoke-SigningScriptFresh -ScriptPath $script:SignScript -PayloadDirectory $payload -SignScript $missing -SignedListPath $listPath

        $result.ExitCode | Should -Be 0 -Because $result.Output
        $result.Output | Should -Match 'not configured'
        $entries = @(Get-Content -LiteralPath $listPath -Raw | ConvertFrom-Json)
        $entries | Should -HaveCount $fixture.RootFirstParty.Count
        foreach ($entry in $entries) {
            $entry.status | Should -Be 'not-configured'
        }

        $required = Invoke-SigningScriptFresh -ScriptPath $script:SignScript -PayloadDirectory $payload -SignScript $missing -RequireSignature

        $required.ExitCode | Should -Be 3 -Because $required.Output
        $required.Output | Should -Match 'not configured'
    }

    It 'Refuses a payload directory inside the repository' {
        $mock = Join-Path $script:Work 'mock-sign.ps1'
        Write-MockSignScript -Path $mock -Mode RecordOnly -LogPath $env:SIGN_MOCK_LOG

        $result = Invoke-SigningScriptFresh -ScriptPath $script:SignScript -PayloadDirectory (Join-Path $script:RepoRoot 'src') -SignScript $mock

        $result.ExitCode | Should -Be 1 -Because $result.Output
        $result.Output | Should -Match 'refused'
    }

    It 'Treats a failing helper as an error' {
        $payload = Join-Path $script:Work 'payload'
        $null = New-SigningPayloadFixture -PayloadDirectory $payload -SignedSource $script:SignedSource
        $mock = Join-Path $script:Work 'mock-sign.ps1'
        Write-MockSignScript -Path $mock -Mode Failing

        $result = Invoke-SigningScriptFresh -ScriptPath $script:SignScript -PayloadDirectory $payload -SignScript $mock

        $result.ExitCode | Should -Be 1 -Because $result.Output
        $result.Output | Should -Match 'Signing script failed'
    }
}
