<#
.SYNOPSIS
    Pins the per-path merge of artifact configuration mappings in
    scripts/omp/build-repository-objects.ps1.

.DESCRIPTION
    The builder used to concatenate the manifest artifactConfigurationFiles
    mappings and the -ArtifactConfigurationFile caller mappings, so a component
    whose manifest already mapped a path got a second package-manifest entry for
    it when the caller mapped the same path, and ArtifactPackageExtractor threw
    on the duplicate at import. Merge-ComponentConfigurationMappings (copied
    verbatim from OpenModulePlatform) de-duplicates by normalized relative path
    with the caller mapping winning.

    The merge cases load the function from the builder's AST. The builder case
    runs the real builder on a throwaway repository with a tiny Node web
    component, so the package is produced by the OpenModulePlatform packager the
    builder calls. That case needs an OpenModulePlatform checkout, resolved the
    same way as Check 15 (OMP_PLATFORM_ROOT, OpenModulePlatformRoot, sibling
    OpenModulePlatform). Without one it fails, unless
    ODVGATEWAY_CHECK15_ALLOW_MISSING_PLATFORM=1 asks for a skip on purpose.
#>

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'Check15Strict.TestHelpers.ps1')
    $mergePlatformRoot = Get-Check15PlatformRoot
    $mergeHasPackager = -not [string]::IsNullOrWhiteSpace($mergePlatformRoot) -and
        (Test-Path -LiteralPath (Join-Path $mergePlatformRoot 'scripts\deployment\new-omp-artifact-package.ps1') -PathType Leaf)
    $skipBuilderCase = (-not $mergeHasPackager) -and (Test-Check15AllowMissingPlatform)
}

Describe 'Artifact configuration mapping merge' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Check15Strict.TestHelpers.ps1')
        $platformRoot = Get-Check15PlatformRoot
        $builderScript = Join-Path $check15RepoRoot 'scripts\omp\build-repository-objects.ps1'

        $builderAst = [System.Management.Automation.Language.Parser]::ParseFile($builderScript, [ref]$null, [ref]$null)
        $mergeDefinition = $builderAst.Find({ param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Merge-ComponentConfigurationMappings'
            }, $true)
        if ($null -eq $mergeDefinition) {
            throw 'Merge-ComponentConfigurationMappings was not found in build-repository-objects.ps1.'
        }
        . ([scriptblock]::Create($mergeDefinition.Extent.Text))

        $manifestContent = '{ "Title": "manifest" }'
        $callerContent = '{ "Title": "caller" }'

        function New-MergeMappingLayout {
            param([Parameter(Mandatory = $true)][string]$Root)

            $manifestFile = Join-Path $Root 'manifest-appsettings.json'
            $callerFile = Join-Path $Root 'caller-appsettings.json'
            $manifestSite = Join-Path $Root 'manifest-site.json'
            $callerSite = Join-Path $Root 'caller-site.json'
            [System.IO.File]::WriteAllText($manifestFile, $manifestContent)
            [System.IO.File]::WriteAllText($callerFile, $callerContent)
            [System.IO.File]::WriteAllText($manifestSite, $manifestContent)
            [System.IO.File]::WriteAllText($callerSite, $callerContent)

            return [ordered]@{
                ManifestAppSettings = "appsettings.json=$manifestFile"
                CallerAppSettings   = "AppSettings.json=$callerFile"
                ManifestSite        = "config\site.json=$manifestSite"
                CallerSite          = "config/site.json=$callerSite"
                CallerFile          = $callerFile
            }
        }

        function New-MergeBuilderRepository {
            # A throwaway repository whose single web-app component is a Node
            # project with a build script that only writes dist/, and whose
            # manifest maps appsettings.json and config/site.json.
            param([Parameter(Mandatory = $true)][string]$Root)

            $webRoot = Join-Path $Root 'web'
            $null = New-Item -ItemType Directory -Path $webRoot -Force
            [System.IO.File]::WriteAllText((Join-Path $webRoot 'package.json'),
                '{ "name": "merge-fixture", "version": "0.0.1", "private": true, "scripts": { "build": "node build.js" } }')
            [System.IO.File]::WriteAllText((Join-Path $webRoot 'build.js'),
                "const fs = require('fs');`nfs.mkdirSync('dist', { recursive: true });`nfs.writeFileSync('dist/plugin.txt', 'fixture');`n")

            $packagingRoot = Join-Path $Root 'Packaging'
            $null = New-Item -ItemType Directory -Path $packagingRoot -Force
            [System.IO.File]::WriteAllText((Join-Path $packagingRoot 'appsettings.json'), $manifestContent)
            [System.IO.File]::WriteAllText((Join-Path $packagingRoot 'site.json'), $manifestContent)

            $manifest = [ordered]@{
                manifestVersion   = 1
                repositoryKey     = 'merge-fixture'
                repositoryVersion = '0.0.1'
                moduleDefinitions = @()
                components        = @(
                    [ordered]@{
                        componentKey               = 'merge-web'
                        moduleKey                  = 'merge_module'
                        appKey                     = 'merge_app'
                        packageType                = 'web-app'
                        targetName                 = 'merge-target'
                        version                    = '0.0.1'
                        projectPath                = 'web'
                        artifactConfigurationFiles = @(
                            [ordered]@{ relativePath = 'appsettings.json'; sourcePath = 'Packaging/appsettings.json' }
                            [ordered]@{ relativePath = 'config\site.json'; sourcePath = 'Packaging/site.json' }
                        )
                    }
                )
            }
            ($manifest | ConvertTo-Json -Depth 6) |
                Set-Content -LiteralPath (Join-Path $Root 'omp-components.json') -Encoding UTF8
        }

        function Get-MergeZipEntryText {
            param(
                [Parameter(Mandatory = $true)][string]$PackagePath,
                [Parameter(Mandatory = $true)][string]$EntryName
            )

            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $archive = [System.IO.Compression.ZipFile]::OpenRead($PackagePath)
            try {
                $entry = $archive.Entries | Where-Object {
                    [string]::Equals(
                        $_.FullName.Replace('\', '/'),
                        $EntryName.Replace('\', '/'),
                        [StringComparison]::OrdinalIgnoreCase)
                } | Select-Object -First 1
                if ($null -eq $entry) {
                    throw "Package entry '$EntryName' is missing from '$PackagePath'."
                }

                $reader = [System.IO.StreamReader]::new($entry.Open())
                try {
                    return $reader.ReadToEnd()
                }
                finally {
                    $reader.Dispose()
                }
            }
            finally {
                $archive.Dispose()
            }
        }
    }

    BeforeEach {
        $tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('odvgw-merge-test-' + [Guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $tempRoot -Force
    }

    AfterEach {
        if (Test-Path -LiteralPath $tempRoot -PathType Container) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Replaces the manifest mapping with the caller mapping for the same path, keeping order stable' {
        $layout = New-MergeMappingLayout -Root $tempRoot
        $merged = Merge-ComponentConfigurationMappings `
            -ComponentKey 'merge-web' `
            -ManifestMappings @($layout.ManifestAppSettings, 'other.json=C:\x\other.json') `
            -CallerMappings @($layout.CallerAppSettings)

        $merged.Count | Should -Be 2
        $merged[0] | Should -Be $layout.CallerAppSettings
        $merged[1] | Should -Be 'other.json=C:\x\other.json'
    }

    It 'Treats case and slash variants as the same relative path' {
        $layout = New-MergeMappingLayout -Root $tempRoot
        $merged = Merge-ComponentConfigurationMappings `
            -ComponentKey 'merge-web' `
            -ManifestMappings @($layout.ManifestSite, $layout.ManifestAppSettings) `
            -CallerMappings @($layout.CallerSite, $layout.CallerAppSettings)

        $merged.Count | Should -Be 2
        $merged[0] | Should -Be $layout.CallerSite
        $merged[1] | Should -Be $layout.CallerAppSettings
    }

    It 'Fails when the caller names the same normalized path twice' {
        $layout = New-MergeMappingLayout -Root $tempRoot
        $message = ''
        try {
            Merge-ComponentConfigurationMappings `
                -ComponentKey 'merge-web' `
                -ManifestMappings @() `
                -CallerMappings @($layout.CallerAppSettings, $layout.ManifestAppSettings) | Out-Null
        }
        catch {
            $message = $_.Exception.Message
        }

        $message | Should -Match "component 'merge-web'"
        $message | Should -Match "'appsettings\.json'"
    }

    It 'Fails when the manifest names the same normalized path twice' {
        $layout = New-MergeMappingLayout -Root $tempRoot
        $message = ''
        try {
            Merge-ComponentConfigurationMappings `
                -ComponentKey 'merge-web' `
                -ManifestMappings @($layout.ManifestAppSettings, $layout.CallerAppSettings) `
                -CallerMappings @() | Out-Null
        }
        catch {
            $message = $_.Exception.Message
        }

        $message | Should -Match "component 'merge-web'"
        $message | Should -Match "'appsettings\.json'"
    }

    It 'Builds one package entry per path with the caller content through the real builder' -Skip:$skipBuilderCase {
        $hasPackager = -not [string]::IsNullOrWhiteSpace($platformRoot) -and
            (Test-Path -LiteralPath (Join-Path $platformRoot 'scripts\deployment\new-omp-artifact-package.ps1') -PathType Leaf)
        $hasPackager | Should -BeTrue -Because "an OpenModulePlatform checkout with scripts\deployment\new-omp-artifact-package.ps1 is required (found '$platformRoot'); set OMP_PLATFORM_ROOT"

        $repo = Join-Path $tempRoot 'repo'
        New-MergeBuilderRepository -Root $repo
        $layout = New-MergeMappingLayout -Root $tempRoot
        $outputRoot = Join-Path $tempRoot 'out'

        & $builderScript -RepositoryRoot $repo -OmpRepositoryRoot $platformRoot -AllComponents `
            -OutputRoot $outputRoot `
            -ArtifactConfigurationFile @(
                "merge-web:AppSettings.json=$($layout.CallerFile)",
                "merge-web:config/site.json=$($layout.CallerFile)"
            ) 6>$null 3>$null | Out-Null

        $packagePath = Join-Path $outputRoot 'artifacts\merge_module__merge_app__web-app__merge-target__0.0.1.zip'
        Test-Path -LiteralPath $packagePath -PathType Leaf | Should -BeTrue

        $packageManifest = Get-MergeZipEntryText -PackagePath $packagePath -EntryName 'omp-artifact-package.json' | ConvertFrom-Json
        $entries = @($packageManifest.configurationFiles)
        $entries.Count | Should -Be 2
        @($entries | ForEach-Object { ([string]$_.relativePath).Replace('\', '/').ToLowerInvariant() } | Sort-Object) |
            Should -Be @('appsettings.json', 'config/site.json')
        foreach ($entry in $entries) {
            Get-MergeZipEntryText -PackagePath $packagePath -EntryName ([string]$entry.source) | Should -Be $callerContent
        }
    }
}
