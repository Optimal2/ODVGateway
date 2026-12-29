[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '',
    Justification = 'Pester 6 assertions are provided by the pinned module.')]
param()

Describe 'build-repository-objects.ps1 platform root publishing' {
    BeforeAll {
        $repositoryRoot = Split-Path -Parent $PSScriptRoot
        $builderScript = Join-Path $repositoryRoot 'scripts\omp\build-repository-objects.ps1'

        . (Join-Path $repositoryRoot 'scripts\omp\validate-component-versions.helpers.ps1')

        function Get-ExpectedCanonicalPlatformRoot {
            param([Parameter(Mandatory = $true)][string]$Path)

            return (Get-OmpCanonicalDirectoryPath -Path $Path).TrimEnd('\', '/')
        }

        function dotnet {
            $dotnetArguments = @($args | ForEach-Object { [string]$_ })
            [System.IO.File]::WriteAllLines($env:OMP_TEST_DOTNET_ARGUMENTS, $dotnetArguments)
            $outputIndex = [Array]::IndexOf($dotnetArguments, '-o')
            if ($outputIndex -ge 0) {
                $payloadPath = $dotnetArguments[$outputIndex + 1]
                $null = New-Item -ItemType Directory -Path $payloadPath -Force
                [System.IO.File]::WriteAllText((Join-Path $payloadPath 'payload.txt'), 'fake payload')
            }
            $global:LASTEXITCODE = 0
        }

        function New-PublishFixture {
            param([Parameter(Mandatory = $true)][string]$Root)

            $null = New-Item -ItemType Directory -Path (Join-Path $Root 'Consumer') -Force
            $null = New-Item -ItemType Directory -Path (Join-Path $Root 'scripts\deployment') -Force
            [System.IO.File]::WriteAllText((Join-Path $Root 'Consumer\Consumer.csproj'), '<Project Sdk="Microsoft.NET.Sdk" />')
            [System.IO.File]::WriteAllText((Join-Path $Root 'omp-components.json'), @'
{
  "manifestVersion": 1,
  "repositoryKey": "consumer",
  "repositoryVersion": "1.0.0",
  "moduleDefinitions": [],
  "components": [
    {
      "componentKey": "fake-worker",
      "moduleKey": "fake_module",
      "appKey": "fake_app",
      "packageType": "worker",
      "targetName": "fake-target",
      "version": "1.0.0",
      "projectPath": "Consumer/Consumer.csproj"
    }
  ]
}
'@)
            [System.IO.File]::WriteAllText((Join-Path $Root 'scripts\deployment\new-omp-artifact-package.ps1'), @'
param(
    [string]$ModuleKey,
    [string]$AppKey,
    [string]$PackageType,
    [string]$TargetName,
    [string]$Version,
    [string]$PayloadPath,
    [string]$OutputPath,
    [string[]]$ConfigurationFile
)
$packageRoot = Join-Path $OutputPath ('staging-' + [Guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $packageRoot -Force
try {
    [System.IO.File]::WriteAllText((Join-Path $packageRoot 'omp-artifact-package.json'), '{"formatVersion":1}')
    $packageName = '{0}__{1}__{2}__{3}__{4}.zip' -f $ModuleKey, $AppKey, $PackageType, $TargetName, $Version
    Compress-Archive -Path (Join-Path $packageRoot 'omp-artifact-package.json') -DestinationPath (Join-Path $OutputPath $packageName) -Force
}
finally {
    Remove-Item -LiteralPath $packageRoot -Recurse -Force
}
'@)
        }

        function Invoke-PublishFixture {
            param(
                [Parameter(Mandatory = $true)][string]$Repository,
                [Parameter(Mandatory = $true)][string]$Platform,
                [Parameter(Mandatory = $true)][string]$Output
            )

            & $builderScript -RepositoryRoot $Repository -OmpRepositoryRoot $Platform `
                -OutputRoot $Output -ComponentKey 'fake-worker' -BuildArtifacts 3>$null | Out-Null
        }
    }

    BeforeEach {
        $workRoot = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
        $consumer = Join-Path $workRoot 'consumer'
        $platform = Join-Path $workRoot 'platform'
        $output = Join-Path $workRoot 'output'
        New-PublishFixture -Root $consumer
        New-PublishFixture -Root $platform
        $previousDotnetArgumentsPath = $env:OMP_TEST_DOTNET_ARGUMENTS
        $env:OMP_TEST_DOTNET_ARGUMENTS = Join-Path $workRoot 'dotnet-arguments.txt'
        $previousOmpPlatformRoot = $env:OMP_PLATFORM_ROOT
        $previousBuildPlatformRoot = $env:OpenModulePlatformRoot
    }

    AfterEach {
        $env:OMP_TEST_DOTNET_ARGUMENTS = $previousDotnetArgumentsPath
        $env:OMP_PLATFORM_ROOT = $previousOmpPlatformRoot
        $env:OpenModulePlatformRoot = $previousBuildPlatformRoot
    }

    It 'passes the configured platform root to a consumer dotnet publish' {
        $configuredRoot = $platform + [System.IO.Path]::DirectorySeparatorChar
        $expectedRoot = Get-ExpectedCanonicalPlatformRoot -Path $platform

        Invoke-PublishFixture -Repository $consumer -Platform $configuredRoot -Output $output

        $dotnetArguments = @(Get-Content -LiteralPath $env:OMP_TEST_DOTNET_ARGUMENTS)
        $dotnetArguments[0] | Should -Be 'publish'
        $dotnetArguments | Should -Contain ('-p:OpenModulePlatformRoot={0}' -f $expectedRoot)
    }

    It 'does not add the platform root when publishing the platform itself' {
        $platformAlias = Join-Path $workRoot 'platform-alias'
        $null = New-Item -ItemType Junction -Path $platformAlias -Target $consumer
        $configuredRoot = $platformAlias + [System.IO.Path]::DirectorySeparatorChar

        Invoke-PublishFixture -Repository $consumer -Platform $configuredRoot -Output $output

        $dotnetArguments = @(Get-Content -LiteralPath $env:OMP_TEST_DOTNET_ARGUMENTS)
        $dotnetArguments[0] | Should -Be 'publish'
        @($dotnetArguments | Where-Object { $_ -like '-p:OpenModulePlatformRoot=*' }).Count | Should -Be 0
    }

    It 'uses OMP_PLATFORM_ROOT when no explicit platform root is passed' {
        # A consumer has no packaging script of its own; a repository that has
        # one is the platform and packages itself.
        Remove-Item -LiteralPath (Join-Path $consumer 'scripts\deployment\new-omp-artifact-package.ps1')
        $env:OMP_PLATFORM_ROOT = $platform + [System.IO.Path]::DirectorySeparatorChar
        $env:OpenModulePlatformRoot = $null
        $expectedRoot = Get-ExpectedCanonicalPlatformRoot -Path $platform

        & $builderScript -RepositoryRoot $consumer `
            -OutputRoot $output -ComponentKey 'fake-worker' -BuildArtifacts 3>$null | Out-Null

        $dotnetArguments = @(Get-Content -LiteralPath $env:OMP_TEST_DOTNET_ARGUMENTS)
        $dotnetArguments[0] | Should -Be 'publish'
        $dotnetArguments | Should -Contain ('-p:OpenModulePlatformRoot={0}' -f $expectedRoot)
    }

    It 'matches the script canonicalization through a directory junction' {
        $platformAlias = Join-Path $workRoot 'platform-alias-root'
        $null = New-Item -ItemType Junction -Path $platformAlias -Target $platform
        $configuredRoot = $platformAlias + [System.IO.Path]::DirectorySeparatorChar
        $expectedRoot = Get-ExpectedCanonicalPlatformRoot -Path $platform

        Invoke-PublishFixture -Repository $consumer -Platform $configuredRoot -Output $output

        $dotnetArguments = @(Get-Content -LiteralPath $env:OMP_TEST_DOTNET_ARGUMENTS)
        $dotnetArguments[0] | Should -Be 'publish'
        $dotnetArguments | Should -Contain ('-p:OpenModulePlatformRoot={0}' -f $expectedRoot)
    }
}
