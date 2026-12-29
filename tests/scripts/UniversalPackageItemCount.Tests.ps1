# Pester assertions are supplied by the repository's pinned module.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '',
    Justification = 'Pester 6 assertions are provided by the pinned module.')]
param()

# The real exporter runs next to a stand-in for the object builder, in its own
# process: a single object fails only in Windows PowerShell 5.1, the runtime of
# the .cmd wrapper, so 5.1 is always tested, whichever runtime runs the suite.
$runtimes = @('powershell.exe')
if ($null -ne (Get-Command -Name 'pwsh.exe' -CommandType Application -ErrorAction SilentlyContinue)) { $runtimes += 'pwsh.exe' }
$runtimeCases = @(foreach ($runtime in $runtimes) { @{ Runtime = $runtime } })
$countCases = @(foreach ($runtime in $runtimes) { foreach ($count in @(1, 3)) { @{ Runtime = $runtime; Count = $count } } })

Describe 'export-universal-package.ps1 by number of packaged objects' {
    BeforeAll {
        $script:Exporter = Join-Path $PSScriptRoot '..\..\scripts\omp\export-universal-package.ps1'
        Add-Type -AssemblyName System.IO.Compression.FileSystem

        function New-ExportFixture {
            param([Parameter(Mandatory = $true)][int]$ObjectCount, [switch]$LockLastObject)

            $root = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N').Substring(0, 8))
            $scripts = Join-Path $root 'scripts\omp'
            foreach ($directory in @($scripts, (Join-Path $root 'out'), (Join-Path $root 'temp'))) {
                $null = New-Item -ItemType Directory -Path $directory -Force
            }

            Copy-Item -LiteralPath $script:Exporter -Destination $scripts
            [System.IO.File]::WriteAllText((Join-Path $root 'omp-components.json'),
                '{ "repositoryKey": "fixture", "repositoryVersion": "1.0.0", "moduleDefinitions": [], "components": [] }')
            $builder = @'
param([string]$RepositoryRoot, [string]$OutputRoot, [string]$Configuration)
$folder = Join-Path $OutputRoot 'widgets'
$null = New-Item -ItemType Directory -Path $folder -Force
for ($number = 1; $number -le __COUNT__; $number++) {
    $path = Join-Path $folder "widget$number.json"
    [System.IO.File]::WriteAllText($path, '{ "widgetVersion": "1.0.0" }')
}
if (__LOCK__) { $global:FixtureLock = [System.IO.File]::Open($path, 'Open', 'Write', 'None') }
'@
            $builder = $builder.Replace('__COUNT__', [string]$ObjectCount).Replace('__LOCK__', $(if ($LockLastObject) { '$true' } else { '$false' }))
            [System.IO.File]::WriteAllText((Join-Path $scripts 'build-repository-objects.ps1'), $builder)
            $package = Join-Path $root 'out\universal.zip'
            [System.IO.File]::WriteAllText($package, 'earlier package')
            return [pscustomobject]@{ Root = $root; Package = $package }
        }

        function Invoke-Export {
            param([Parameter(Mandatory = $true)][object]$Fixture, [Parameter(Mandatory = $true)][string]$Runtime)

            # The exporter's work folder then lies in the fixture and is removed with it.
            # A PowerShell 7 parent puts its own modules on the path, and 5.1 cannot load those.
            $saved = @{ TEMP = $env:TEMP; TMP = $env:TMP; PSModulePath = $env:PSModulePath }
            $preference = $ErrorActionPreference
            try {
                $env:TEMP = Join-Path $Fixture.Root 'temp'
                $env:TMP = $env:TEMP
                if ($Runtime -eq 'powershell.exe') { $env:PSModulePath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Modules' }
                $ErrorActionPreference = 'Continue'
                $output = & $Runtime -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned `
                    -File (Join-Path $Fixture.Root 'scripts\omp\export-universal-package.ps1') `
                    -RepositoryRoot $Fixture.Root -OutputPath $Fixture.Package 2>&1 | Out-String
                return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
            }
            finally {
                $ErrorActionPreference = $preference
                foreach ($name in $saved.Keys) { Set-Item -Path "Env:$name" -Value $saved[$name] }
            }
        }

        function Get-PackedItemCount {
            param([Parameter(Mandatory = $true)][string]$Path)

            $archive = [System.IO.Compression.ZipFile]::OpenRead($Path)
            try {
                $reader = [System.IO.StreamReader]::new($archive.GetEntry('omp-universal-package.json').Open())
                try { $manifest = $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose() }
                $items = @($manifest.items)
                foreach ($item in $items) {
                    if ($null -eq $archive.GetEntry($item.path)) { throw "$($item.path) is listed but not packed." }
                }
                return $items.Count
            }
            finally {
                $archive.Dispose()
            }
        }

        function Get-OutputName {
            param([Parameter(Mandatory = $true)][object]$Fixture)

            return (Get-ChildItem -LiteralPath (Split-Path -Parent $Fixture.Package) -Force).Name -join ','
        }
    }

    It 'replaces the earlier package and reports <Count> item(s) in <Runtime>' -TestCases $countCases {
        param($Runtime, $Count)

        $fixture = New-ExportFixture -ObjectCount $Count
        $result = Invoke-Export -Fixture $fixture -Runtime $Runtime

        $result.ExitCode | Should -Be 0 -Because $result.Output
        $result.Output | Should -Match "Package items: $Count(\s|$)"
        Get-PackedItemCount -Path $fixture.Package | Should -Be $Count
        Get-OutputName -Fixture $fixture | Should -Be 'universal.zip'
    }

    It 'replaces a read-only earlier package in <Runtime>' -TestCases $runtimeCases {
        param($Runtime)

        $fixture = New-ExportFixture -ObjectCount 2
        Set-ItemProperty -LiteralPath $fixture.Package -Name IsReadOnly -Value $true
        $result = Invoke-Export -Fixture $fixture -Runtime $Runtime

        $result.ExitCode | Should -Be 0 -Because $result.Output
        Get-PackedItemCount -Path $fixture.Package | Should -Be 2
    }

    It 'preserves read-only status when replacement is blocked in <Runtime>' -TestCases $runtimeCases {
        param($Runtime)

        $fixture = New-ExportFixture -ObjectCount 1
        Set-ItemProperty -LiteralPath $fixture.Package -Name IsReadOnly -Value $true
        $lock = [System.IO.File]::Open($fixture.Package, 'Open', 'Read', 'Read')
        try {
            $result = Invoke-Export -Fixture $fixture -Runtime $Runtime
        }
        finally { $lock.Dispose() }

        $result.ExitCode | Should -Not -Be 0
        [System.IO.File]::ReadAllText($fixture.Package) | Should -Be 'earlier package'
        (Get-Item -LiteralPath $fixture.Package).IsReadOnly | Should -BeTrue
    }

    It 'creates the package when there is no earlier one in <Runtime>' -TestCases $runtimeCases {
        param($Runtime)

        $fixture = New-ExportFixture -ObjectCount 1
        Remove-Item -LiteralPath $fixture.Package
        $result = Invoke-Export -Fixture $fixture -Runtime $Runtime

        $result.ExitCode | Should -Be 0 -Because $result.Output
        Get-PackedItemCount -Path $fixture.Package | Should -Be 1
        Get-OutputName -Fixture $fixture | Should -Be 'universal.zip'
    }

    It 'stops and keeps the earlier package when there is nothing to pack in <Runtime>' -TestCases $runtimeCases {
        param($Runtime)

        $fixture = New-ExportFixture -ObjectCount 0
        $result = Invoke-Export -Fixture $fixture -Runtime $Runtime

        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match 'No portable objects'
        [System.IO.File]::ReadAllText($fixture.Package) | Should -Be 'earlier package'
        Get-OutputName -Fixture $fixture | Should -Be 'universal.zip'
    }

    It 'keeps the earlier package when writing the new one fails in <Runtime>' -TestCases $runtimeCases {
        param($Runtime)

        $fixture = New-ExportFixture -ObjectCount 2 -LockLastObject
        $result = Invoke-Export -Fixture $fixture -Runtime $Runtime

        $result.ExitCode | Should -Not -Be 0
        $result.Output | Should -Match 'Add-ZipEntryFromFile|widget2\.json'
        [System.IO.File]::ReadAllText($fixture.Package) | Should -Be 'earlier package'
        Get-OutputName -Fixture $fixture | Should -Be 'universal.zip'
    }
}
