[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '',
    Justification = 'Assertions use the repository-pinned Pester 6.1.0 module.')]
param()

Describe 'Check 13 watches repository-wide .NET build inputs' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Validate-ComponentVersions.TestHelpers.ps1')

        function Complete-BuildInputCommit {
            param(
                [Parameter(Mandatory = $true)][string]$RootPath,
                [Parameter(Mandatory = $true)][string]$Message
            )

            & git -C $RootPath add -A
            if ($LASTEXITCODE -ne 0) { throw 'git add failed.' }
            & git -C $RootPath commit -m $Message --quiet
            if ($LASTEXITCODE -ne 0) { throw 'git commit failed.' }
        }

        function New-BuildInputRepository {
            param([Parameter(Mandatory = $true)][string]$RootPath)

            $validatorPath = New-TemporaryTestRepository -RootPath $RootPath
            $projectText = @'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="Runtime.Library" />
    <ProjectReference Include="..\Library\Library.csproj" />
  </ItemGroup>
</Project>
'@
            [System.IO.File]::WriteAllText((Join-Path $RootPath 'TestApp\TestApp.csproj'), $projectText, [System.Text.Encoding]::UTF8)

            $libraryDirectory = Join-Path $RootPath 'Library'
            $null = New-Item -ItemType Directory -Path $libraryDirectory -Force
            $libraryText = @'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="Transitive.Library" />
  </ItemGroup>
</Project>
'@
            [System.IO.File]::WriteAllText((Join-Path $libraryDirectory 'Library.csproj'), $libraryText, [System.Text.Encoding]::UTF8)

            $testDirectory = Join-Path $RootPath 'TestApp.Tests'
            $null = New-Item -ItemType Directory -Path $testDirectory -Force
            $testProjectText = @'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <IsTestProject>true</IsTestProject>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="TestOnly.Library" />
  </ItemGroup>
</Project>
'@
            [System.IO.File]::WriteAllText((Join-Path $testDirectory 'TestApp.Tests.csproj'), $testProjectText, [System.Text.Encoding]::UTF8)

            $centralPackageText = @'
<Project>
  <ItemGroup>
    <PackageVersion Include="Runtime.Library" Version="1.0.0" />
    <PackageVersion Include="Transitive.Library" Version="1.0.0" />
    <PackageVersion Include="TestOnly.Library" Version="1.0.0" />
    <PackageVersion Include="Unrelated.Library" Version="1.0.0" />
  </ItemGroup>
</Project>
'@
            [System.IO.File]::WriteAllText((Join-Path $RootPath 'Directory.Packages.props'), $centralPackageText, [System.Text.Encoding]::UTF8)
            Complete-BuildInputCommit -RootPath $RootPath -Message 'Add build input fixtures'

            return [pscustomobject]@{
                ValidatorPath = $validatorPath
                BaseCommit = (& git -C $RootPath rev-parse HEAD).Trim()
            }
        }

        function Update-CentralPackageVersion {
            param(
                [Parameter(Mandatory = $true)][string]$RootPath,
                [Parameter(Mandatory = $true)][string]$PackageId,
                [Parameter(Mandatory = $true)][string]$Version
            )

            $centralPackagePath = Join-Path $RootPath 'Directory.Packages.props'
            $document = [System.Xml.XmlDocument]::new()
            $document.Load($centralPackagePath)
            $found = $false
            foreach ($packageVersion in @($document.SelectNodes('//*[local-name()="PackageVersion"]'))) {
                if ([string]::Equals($packageVersion.GetAttribute('Include'), $PackageId, [StringComparison]::Ordinal)) {
                    $packageVersion.SetAttribute('Version', $Version)
                    $found = $true
                    break
                }
            }
            if (-not $found) { throw "Package '$PackageId' was not found in the fixture." }
            $document.Save($centralPackagePath)
            Complete-BuildInputCommit -RootPath $RootPath -Message "Update $PackageId"
        }

        function Set-BuildInputVersions {
            param(
                [Parameter(Mandatory = $true)][string]$RootPath,
                [Parameter(Mandatory = $true)][string]$ComponentVersion,
                [Parameter(Mandatory = $true)][string]$RepositoryVersion
            )

            $manifestPath = Join-Path $RootPath 'omp-components.json'
            $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $manifest.components[0].version = $ComponentVersion
            $manifest.repositoryVersion = $RepositoryVersion
            [System.IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 10), [System.Text.Encoding]::UTF8)
        }

        function Write-BuildInputFile {
            param(
                [Parameter(Mandatory = $true)][string]$RootPath,
                [Parameter(Mandatory = $true)][string]$RelativePath,
                [Parameter(Mandatory = $true)][string]$Content
            )

            $path = Join-Path $RootPath $RelativePath
            $parent = Split-Path -Parent $path
            $null = New-Item -ItemType Directory -Path $parent -Force
            [System.IO.File]::WriteAllText($path, $Content, [System.Text.Encoding]::UTF8)
            Complete-BuildInputCommit -RootPath $RootPath -Message "Change $RelativePath"
        }
    }

    BeforeEach {
        $script:repoRoot = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
        $script:repo = New-BuildInputRepository -RootPath $script:repoRoot
    }

    AfterEach {
        Remove-TemporaryTestRepository -RootPath $script:repoRoot
    }

    It 'ignores only the release version, not a simultaneous build change' {
        $props = '<Project><PropertyGroup><Version>1.0.0</Version></PropertyGroup></Project>'
        Write-BuildInputFile $script:repoRoot 'Directory.Build.props' $props
        $baseline = git -C $script:repoRoot rev-parse HEAD
        Write-BuildInputFile $script:repoRoot 'Directory.Build.props' ($props.Replace('1.0.0','1.0.1'))
        $result = Invoke-ValidatorWithOutput -ValidatorPath $script:repo.ValidatorPath -BaseCommit $baseline
        $result.ExitCode | Should -Be 0 -Because $result.Output

        Write-BuildInputFile $script:repoRoot 'Directory.Build.props' ($props.Replace('1.0.0','1.0.1').Replace('</PropertyGroup>', '<Optimize>true</Optimize></PropertyGroup>'))
        $result = Invoke-ValidatorWithOutput -ValidatorPath $script:repo.ValidatorPath -BaseCommit $baseline
        $result.ExitCode | Should -Not -Be 0
    }

    It 'Requires a bump when a runtime package version changes' {
        Update-CentralPackageVersion -RootPath $script:repoRoot -PackageId 'Runtime.Library' -Version '1.0.1'

        $result = Invoke-ValidatorWithOutput -ValidatorPath $script:repo.ValidatorPath -BaseCommit $script:repo.BaseCommit

        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match "Directory\.Packages\.props \(Runtime\.Library\): '1\.0\.0' -> '1\.0\.1'"
    }

    It 'Requires a bump when a package in the transitive ProjectReference closure changes' {
        Update-CentralPackageVersion -RootPath $script:repoRoot -PackageId 'Transitive.Library' -Version '1.0.1'

        $result = Invoke-ValidatorWithOutput -ValidatorPath $script:repo.ValidatorPath -BaseCommit $script:repo.BaseCommit

        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match 'Directory\.Packages\.props \(Transitive\.Library\)'
    }

    It 'Allows a test-only package update without a component bump' {
        Update-CentralPackageVersion -RootPath $script:repoRoot -PackageId 'TestOnly.Library' -Version '1.0.1'

        $result = Invoke-ValidatorWithOutput -ValidatorPath $script:repo.ValidatorPath -BaseCommit $script:repo.BaseCommit

        $result.ExitCode | Should -Be 0 -Because $result.Output
    }

    It 'Allows an unreferenced package update without a component bump' {
        Update-CentralPackageVersion -RootPath $script:repoRoot -PackageId 'Unrelated.Library' -Version '1.0.1'

        $result = Invoke-ValidatorWithOutput -ValidatorPath $script:repo.ValidatorPath -BaseCommit $script:repo.BaseCommit

        $result.ExitCode | Should -Be 0 -Because $result.Output
    }

    It 'Accepts a runtime package update with strictly greater component and repository versions' {
        Update-CentralPackageVersion -RootPath $script:repoRoot -PackageId 'Runtime.Library' -Version '1.0.1'
        Set-BuildInputVersions -RootPath $script:repoRoot -ComponentVersion '1.0.1' -RepositoryVersion '1.0.1'
        Complete-BuildInputCommit -RootPath $script:repoRoot -Message 'Bump versions with the runtime package'

        $result = Invoke-ValidatorWithOutput -ValidatorPath $script:repo.ValidatorPath -BaseCommit $script:repo.BaseCommit

        $result.ExitCode | Should -Be 0 -Because $result.Output
    }

    It 'Requires a bump when repository-wide input <RelativePath> changes' -ForEach @(
        @{ RelativePath = 'Directory.Build.props'; Content = '<Project><PropertyGroup><Deterministic>true</Deterministic></PropertyGroup></Project>' }
        @{ RelativePath = 'Directory.Build.targets'; Content = '<Project><Target Name="Changed" /></Project>' }
        @{ RelativePath = 'global.json'; Content = '{ "sdk": { "version": "8.0.100" } }' }
        @{ RelativePath = 'build\Repository.props'; Content = '<Project><PropertyGroup><Changed>true</Changed></PropertyGroup></Project>' }
    ) {
        Write-BuildInputFile -RootPath $script:repoRoot -RelativePath $RelativePath -Content $Content

        $result = Invoke-ValidatorWithOutput -ValidatorPath $script:repo.ValidatorPath -BaseCommit $script:repo.BaseCommit

        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match "Component 'test_app' project files changed since .* were not bumped \(LOCKSTEP\)"
    }
}
