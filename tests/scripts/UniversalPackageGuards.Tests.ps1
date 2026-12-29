BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    $script:BuilderScript = Join-Path $script:RepoRoot 'scripts/omp/build-repository-objects.ps1'
    $script:WrapperScript = Join-Path $script:RepoRoot 'scripts/omp/build-universal-package.ps1'
    $script:ExporterScript = Join-Path $script:RepoRoot 'scripts/omp/export-universal-package.ps1'

    function New-GuardFixture {
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ('universal-guard-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        return $root
    }

    function Remove-GuardFixture {
        param([string]$Root)

        if (-not [string]::IsNullOrWhiteSpace($Root) -and (Test-Path -LiteralPath $Root)) {
            Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    function New-ObjectBuilderFixture {
        # Minimal repository layout for build-repository-objects.ps1: a manifest
        # with one component, a prebuilt package for it, a stub for the OMP
        # artifact packager (never invoked on the reuse path), and a customer
        # configuration source file for the artifact mapping.
        param([string]$Root)

        $manifest = [ordered]@{
            repositoryKey     = 'guard-fixture'
            repositoryVersion = '0.0.1'
            components        = @(
                [ordered]@{
                    componentKey = 'guard-test-web'
                    moduleKey    = 'guard-module'
                    appKey       = 'guard-app'
                    packageType  = 'web-app'
                    targetName   = 'guard-target'
                    version      = '0.0.1'
                }
            )
            moduleDefinitions = @()
        }
        $manifest | ConvertTo-Json -Depth 10 |
            Set-Content -LiteralPath (Join-Path $Root 'omp-components.json') -Encoding UTF8

        $packageName = 'guard-module__guard-app__web-app__guard-target__0.0.1.zip'
        $artifactsDir = Join-Path $Root 'artifacts'
        New-Item -ItemType Directory -Path $artifactsDir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $artifactsDir $packageName), 'prebuilt')

        $configDir = Join-Path $Root 'customer-config'
        New-Item -ItemType Directory -Path $configDir -Force | Out-Null
        $configSource = Join-Path $configDir 'appsettings.json'
        '{ "mode": "customer" }' | Set-Content -LiteralPath $configSource -Encoding UTF8

        $stubDir = Join-Path $Root 'scripts/deployment'
        New-Item -ItemType Directory -Path $stubDir -Force | Out-Null
        '# Stub for the OMP artifact packager. Not invoked on the reuse path.' |
            Set-Content -LiteralPath (Join-Path $stubDir 'new-omp-artifact-package.ps1') -Encoding UTF8

        return @{
            ConfigSource = $configSource
            OutputRoot   = (Join-Path $Root 'out')
        }
    }

    function New-ExporterFixture {
        # Minimal repository layout for export-universal-package.ps1: a manifest
        # plus the OMP packager stub so the object builder can run to completion
        # when no guard stops the export.
        param([string]$Root)

        $manifest = [ordered]@{
            repositoryKey     = 'guard-fixture'
            repositoryVersion = '0.0.1'
            components        = @(
                [ordered]@{
                    componentKey = 'guard-module-comp'
                    moduleKey    = 'guard-module'
                    appKey       = 'guard-app'
                    packageType  = 'worker-service'
                    targetName   = 'guard-target'
                    version      = '0.0.1'
                }
            )
            moduleDefinitions = @(
                [ordered]@{
                    moduleKey         = 'guard-module'
                    definitionVersion = '0.0.1'
                    path              = 'defs/guard-one.module-definition.json'
                }
                [ordered]@{
                    moduleKey         = 'guard-module'
                    definitionVersion = '0.0.1'
                    path              = 'defs/guard-two.module-definition.json'
                }
            )
        }
        $manifest | ConvertTo-Json -Depth 10 |
            Set-Content -LiteralPath (Join-Path $Root 'omp-components.json') -Encoding UTF8

        $defsDir = Join-Path $Root 'defs'
        New-Item -ItemType Directory -Path $defsDir -Force | Out-Null
        '{ "moduleKey": "guard-module", "definitionVersion": "0.0.1" }' |
            Set-Content -LiteralPath (Join-Path $defsDir 'guard-one.module-definition.json') -Encoding UTF8
        '{ "moduleKey": "guard-module", "definitionVersion": "0.0.1" }' |
            Set-Content -LiteralPath (Join-Path $defsDir 'guard-two.module-definition.json') -Encoding UTF8

        $stubDir = Join-Path $Root 'scripts/deployment'
        New-Item -ItemType Directory -Path $stubDir -Force | Out-Null
        '# Stub for the OMP artifact packager.' |
            Set-Content -LiteralPath (Join-Path $stubDir 'new-omp-artifact-package.ps1') -Encoding UTF8

        $hostConfig = Join-Path $Root 'customer-host.json'
        '{ "host": "customer" }' | Set-Content -LiteralPath $hostConfig -Encoding UTF8

        return @{ HostConfig = $hostConfig }
    }
}

Describe 'Universal package guards' {
    Context 'Artifact configuration with a reused package (B029-1)' {
        It 'Fails instead of reusing the existing package unchanged' {
            $root = New-GuardFixture
            try {
                $parts = New-ObjectBuilderFixture -Root $root
                $mapping = 'guard-test-web:appsettings.json={0}' -f $parts.ConfigSource
                {
                    & $script:BuilderScript `
                        -RepositoryRoot $root `
                        -OutputRoot $parts.OutputRoot `
                        -AllComponents `
                        -ArtifactConfigurationFile $mapping
                } | Should -Throw -ExpectedMessage '*reused unchanged*'
            }
            finally {
                Remove-GuardFixture -Root $root
            }
        }
    }

    Context 'Host-specific naming from the wrapper (B029-3)' {
        It 'Names the package for the profile target when no explicit target is passed' {
            $root = New-GuardFixture
            try {
                # The wrapper resolves the exporter next to itself, so the test
                # runs a copy of the real wrapper beside a stub exporter that
                # only records the OutputPath it receives.
                $binDir = Join-Path $root 'bin'
                New-Item -ItemType Directory -Path $binDir -Force | Out-Null
                Copy-Item -LiteralPath $script:WrapperScript -Destination (Join-Path $binDir 'build-universal-package.ps1') -Force
                @'
param(
    [string]$OutputPath,
    [Parameter(ValueFromRemainingArguments = $true)]
    $Remaining
)
Set-Content -LiteralPath $env:UNIVERSAL_GUARD_PROBE -Value $OutputPath -Encoding UTF8
'@ | Set-Content -LiteralPath (Join-Path $binDir 'export-universal-package.ps1') -Encoding UTF8

                $manifest = [ordered]@{
                    repositoryKey     = 'guard-fixture'
                    repositoryVersion = '0.0.1'
                }
                $manifest | ConvertTo-Json -Depth 10 |
                    Set-Content -LiteralPath (Join-Path $root 'omp-components.json') -Encoding UTF8

                $profile = [ordered]@{ targetHostProfile = 'acme-customer' }
                $profilePath = Join-Path $root 'customer.package-profile.json'
                $profile | ConvertTo-Json -Depth 10 |
                    Set-Content -LiteralPath $profilePath -Encoding UTF8

                $probeFile = Join-Path $root 'probe.txt'
                $env:UNIVERSAL_GUARD_PROBE = $probeFile
                try {
                    & 'pwsh' -NoProfile -NonInteractive -File (Join-Path $binDir 'build-universal-package.ps1') `
                        -RepositoryRoot $root `
                        -OutputDirectory (Join-Path $root 'packages') `
                        -HostProfilePath $profilePath `
                        -PackageVersion '1.2.3-test'
                    $LASTEXITCODE | Should -Be 0
                }
                finally {
                    Remove-Item Env:UNIVERSAL_GUARD_PROBE -ErrorAction SilentlyContinue
                }

                $recorded = Get-Content -LiteralPath $probeFile -Raw -Encoding UTF8
                $recorded | Should -Match '__acme-customer__'
                $recorded | Should -Not -Match '__global__'
            }
            finally {
                Remove-GuardFixture -Root $root
            }
        }
    }

    Context 'Host-specific content without a target (B030-1)' {
        It 'Fails when the host profile has no target host profile' {
            $root = New-GuardFixture
            try {
                $parts = New-ExporterFixture -Root $root
                $profile = [ordered]@{
                    hostConfigurationFiles = @($parts.HostConfig)
                }
                $profilePath = Join-Path $root 'customer.package-profile.json'
                $profile | ConvertTo-Json -Depth 10 |
                    Set-Content -LiteralPath $profilePath -Encoding UTF8

                {
                    & $script:ExporterScript `
                        -RepositoryRoot $root `
                        -OutputPath (Join-Path $root 'pkg.zip') `
                        -AllComponents `
                        -BuildArtifacts `
                        -HostProfilePath $profilePath
                } | Should -Throw -ExpectedMessage '*has no targetHostProfile*'
            }
            finally {
                Remove-GuardFixture -Root $root
            }
        }

        It 'Fails when host configuration files are given without a target' {
            $root = New-GuardFixture
            try {
                $parts = New-ExporterFixture -Root $root
                {
                    & $script:ExporterScript `
                        -RepositoryRoot $root `
                        -OutputPath (Join-Path $root 'pkg.zip') `
                        -AllComponents `
                        -BuildArtifacts `
                        -HostConfigurationFile $parts.HostConfig
                } | Should -Throw -ExpectedMessage '*cannot be included in a global package*'
            }
            finally {
                Remove-GuardFixture -Root $root
            }
        }

        It 'Fails when artifact configuration mappings are given without a target' {
            $root = New-GuardFixture
            try {
                $parts = New-ExporterFixture -Root $root
                {
                    & $script:ExporterScript `
                        -RepositoryRoot $root `
                        -OutputPath (Join-Path $root 'pkg.zip') `
                        -AllComponents `
                        -BuildArtifacts `
                        -ArtifactConfigurationFile ("guard-test-web:appsettings.json={0}" -f $parts.HostConfig)
                } | Should -Throw -ExpectedMessage '*cannot be included in a global package*'
            }
            finally {
                Remove-GuardFixture -Root $root
            }
        }

        It 'Builds a global package when no host inputs are given' {
            $root = New-GuardFixture
            try {
                $null = New-ExporterFixture -Root $root
                $outputPath = Join-Path $root 'guard-fixture__global__0.0.1.zip'
                {
                    & $script:ExporterScript `
                        -RepositoryRoot $root `
                        -OutputPath $outputPath `
                        -AllComponents `
                        -BuildArtifacts
                } | Should -Not -Throw
                Test-Path -LiteralPath $outputPath -PathType Leaf | Should -BeTrue
            }
            finally {
                Remove-GuardFixture -Root $root
            }
        }
    }
}
