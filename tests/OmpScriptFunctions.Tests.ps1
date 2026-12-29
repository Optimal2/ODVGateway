#Requires -Version 5.1
# Pester assertions are supplied by the repository's pinned Pester 6 module.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '',
    Justification = 'Pester 6 assertions are provided by the pinned module.')]
param()

# Loads the functions from the scripts themselves, so no repository, build or
# platform checkout is needed. OpenModulePlatform tests the complete scripts.
Describe 'OMP packaging and validation functions' {
    BeforeAll {
        $scriptFolder = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\omp'
        . (Join-Path $scriptFolder 'validate-component-versions.helpers.ps1')
        foreach ($source in @(
                @{ Script = 'build-repository-objects.ps1'; Functions = @('Merge-ComponentConfigurationMappings', 'Resolve-PathFromBase', 'Get-BuildRepositoryFinalPath', 'Find-OmpRepositoryRoot') }
                @{ Script = 'validate-component-versions.ps1'; Functions = @('Get-ProjectPackageReferenceClosure') }
            )) {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $scriptFolder $source.Script), [ref]$null, [ref]$null)
            foreach ($functionName in $source.Functions) {
                $definition = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName }.GetNewClosure(), $true)
                . ([scriptblock]::Create($definition.Extent.Text))
            }
        }
    }

    BeforeEach {
        $workRoot = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
        $repository = Join-Path $workRoot 'repository'
        $null = New-Item -ItemType Directory -Path $repository
    }

    It 'names the component when a configuration mapping uses the path <Path>' -ForEach @(
        @{ Path = './config/site.json' }
        @{ Path = 'config\..\site.json' }
        @{ Path = 'C:\config\site.json' }
    ) {
        { Merge-ComponentConfigurationMappings -ComponentKey 'fake-web' -ManifestMappings @('config/site.json=C:\x\site.json') -CallerMappings @("$Path=C:\y\site.json") } |
            Should -Throw "*component 'fake-web'*must stay inside the package*"
    }

    It 'names the link and its target when a platform junction points nowhere' {
        $target = Join-Path $workRoot 'removed'
        $link = Join-Path $workRoot 'link'
        $null = New-Item -ItemType Directory -Path $target
        $null = New-Item -ItemType Junction -Path $link -Target $target
        [System.IO.Directory]::Delete($target)
        try {
            { Get-BuildRepositoryFinalPath -Path $link -BasePath $repository } | Should -Throw "*link' links to '*removed', which does not exist.*"
        }
        finally {
            # Remove-Item in Windows PowerShell 5.1 cannot remove such a link.
            [System.IO.Directory]::Delete($link)
        }
    }

    Context 'platform root' {
        BeforeEach {
            $savedRoots = @($env:OMP_PLATFORM_ROOT, $env:OpenModulePlatformRoot)
            $env:OMP_PLATFORM_ROOT = $null
            $env:OpenModulePlatformRoot = $null
            foreach ($checkout in 'OpenModulePlatform', 'other') {
                $deployment = Join-Path $workRoot "$checkout/scripts/deployment"
                $null = New-Item -ItemType Directory -Path $deployment -Force
                [System.IO.File]::WriteAllText((Join-Path $deployment 'new-omp-artifact-package.ps1'), '')
            }
        }

        AfterEach {
            $env:OMP_PLATFORM_ROOT, $env:OpenModulePlatformRoot = $savedRoots
        }

        It 'uses the sibling checkout when no root is named' {
            Find-OmpRepositoryRoot -ConfiguredRoot '' -CurrentRepositoryRoot $repository | Should -Be (Join-Path $workRoot 'OpenModulePlatform')
        }

        It 'refuses <Name> that is not a platform checkout instead of using the sibling' -ForEach @(
            @{ Name = 'OMP_PLATFORM_ROOT' }
            @{ Name = 'OpenModulePlatformRoot' }
        ) {
            [Environment]::SetEnvironmentVariable($Name, $repository, 'Process')

            { Find-OmpRepositoryRoot -ConfiguredRoot '' -CurrentRepositoryRoot $repository } | Should -Throw "*named by $Name is not a platform checkout*"
        }

        It 'refuses environment variables that name different checkouts' {
            $env:OMP_PLATFORM_ROOT = Join-Path $workRoot 'OpenModulePlatform'
            $env:OpenModulePlatformRoot = Join-Path $workRoot 'other'

            { Find-OmpRepositoryRoot -ConfiguredRoot '' -CurrentRepositoryRoot $repository } | Should -Throw '*name different platform checkouts*'
        }
    }

    Context 'package references of a project and the projects it references' {
        BeforeAll {
            function Get-FixtureClosure {
                $script:closureErrors = [System.Collections.Generic.List[string]]::new()
                Get-ProjectPackageReferenceClosure -ProjectPath 'App/App.csproj' -RepositoryRoot $repository -Errors $script:closureErrors -ComponentKey 'app'
            }

            function Write-FixtureProject {
                param([string]$Path, [string]$Content)

                $file = Join-Path $repository $Path
                $null = New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force
                [System.IO.File]::WriteAllText($file, "<Project><ItemGroup>$Content</ItemGroup></Project>")
            }
        }

        It 'follows the referenced project, not another one in the same folder' {
            Write-FixtureProject -Path 'App/App.csproj' -Content '<ProjectReference Include="..\Library\Library.csproj" />'
            Write-FixtureProject -Path 'Library/Another.csproj' -Content '<PackageReference Include="Wrong.Package" />'
            Write-FixtureProject -Path 'Library/Library.csproj' -Content '<PackageReference Include="Right.Package" />'

            Get-FixtureClosure | Should -Be @('Right.Package')
            $script:closureErrors.Count | Should -Be 0
        }

        It 'reports a referenced project that is missing in the repository' {
            Write-FixtureProject -Path 'App/App.csproj' -Content '<ProjectReference Include="..\Missing\Missing.csproj" />'

            Get-FixtureClosure | Should -BeNullOrEmpty
            ($script:closureErrors -join ' ') | Should -Match 'Missing\.csproj.*does not exist'
        }

        It 'accepts a missing project whose condition asks whether it exists' {
            Write-FixtureProject -Path 'App/App.csproj' -Content '<PackageReference Include="Right.Package" /><ProjectReference Include="..\Missing\Missing.csproj" Condition="Exists(''..\Missing\Missing.csproj'')" />'

            Get-FixtureClosure | Should -Be @('Right.Package')
            $script:closureErrors.Count | Should -Be 0
        }
    }
}
