#requires -Version 7.0
<#
.SYNOPSIS
    Tests ODVGateway MSI payload extraction or administrator-file preservation.

.DESCRIPTION
    Extract mode performs an administrative installation into a fresh scratch
    directory and compares every extracted file with the release zip's payload
    by relative path and SHA-256. When the build script was run with -Sign,
    the only files whose bytes are allowed to differ from the zip are the ones
    listed in the matching ODVGateway-<version>.signed-files.json with
    status "signed"; for those, the extracted SHA-256 must equal
    sha256After. All other files must be byte-identical to the zip.

    Upgrade mode must be started from an elevated PowerShell 7 session. It
    never attempts to elevate itself. By default it builds two MSIs from the
    same zip, one as version N and one as version N+1, then verifies first
    install, upgrade, repair, and uninstall. The script refuses to run if
    any product related to the ODVGateway UpgradeCode is registered and
    verifies that no related product remains after cleanup. Existing
    administrator files are checked byte-for-byte after every relevant
    operation. Installation targets are fresh directories below the test run
    directory; IIS is never touched.

    Exit codes: 0 = passed, 1 = test or execution failure, 10 = upgrade test
    not run because the session is not elevated, 11 = related product already
    registered so the upgrade test refused to run, 12 = expected signed-files
    manifest missing for a signed extract, 13 = signed-files manifest lists
    a file whose extracted bytes do not equal sha256After, 14 = extract found
    a difference outside the signed-files list.

.PARAMETER Mode
    Extract compares an MSI with its input zip. Upgrade runs the elevated
    install, upgrade, repair, and uninstall sequence.

.PARAMETER MsiPath
    Extract mode: MSI to test.

.PARAMETER PublishZip
    Extract mode: release distribution zip that produced the MSI.

.PARAMETER SignedFilesManifest
    Extract mode: optional path to the ODVGateway-<version>.signed-files.json
    manifest written next to the MSI when the build ran with -Sign. Omit it
    when the MSI is unsigned; pass it explicitly when the MSI is signed and
    the manifest is not next to the MSI.

.PARAMETER BuildScript
    Upgrade mode: path to scripts/build-standalone-installer.ps1. Defaults
    to that script in the same directory as this test.

.PARAMETER CurrentVersion
    Upgrade mode: three-part version used for the first MSI. Defaults to
    0.1.99 so the run does not collide with any shipped product version.

.PARAMETER NextVersion
    Upgrade mode: three-part version used for the upgraded MSI. Defaults
    to 0.1.100, one bump above CurrentVersion.

.PARAMETER PublishZip
    Upgrade mode: optional ODVGateway-<tag>.zip. When omitted, the test
    rebuilds the zip with the same two commands the release workflow uses:
    dotnet publish src/ODVGateway/ODVGateway.csproj --configuration Release
    --output publish/ODVGateway then Compress-Archive.

.PARAMETER ScratchRoot
    Parent for a unique test run directory. Defaults to ODVGateway-installer-
    tests below AO_JOB_SCRATCH when set, otherwise the repository's ignored
    artifacts/standalone-installer-tests directory. The script never removes or
    reuses the parent or an existing run directory.

.PARAMETER PrecheckOnly
    Upgrade mode: run only the related-product safety check. Returns 11
    without any MSI transaction if a related product is registered, otherwise
    returns 0.

.EXAMPLE
    pwsh -NoProfile -NonInteractive -File scripts/test-standalone-installer.ps1 -Mode Extract -MsiPath .\ODVGateway-0.1.46.msi -PublishZip .\ODVGateway-v0.1.46.zip

.EXAMPLE
    pwsh -NoProfile -NonInteractive -File scripts/test-standalone-installer.ps1 -Mode Upgrade -ScratchRoot G:\AI_Workdir\odvgw-installer-tests
#>
[CmdletBinding(DefaultParameterSetName = 'Upgrade')]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Extract', 'Upgrade')]
    [string]$Mode,

    [Parameter(Mandatory = $true, ParameterSetName = 'Extract')]
    [string]$MsiPath,

    [Parameter(Mandatory = $true, ParameterSetName = 'Extract')]
    [string]$PublishZip,

    [Parameter(ParameterSetName = 'Extract')]
    [string]$SignedFilesManifest = '',

    [Parameter(ParameterSetName = 'Upgrade')]
    [string]$BuildScript = (Join-Path $PSScriptRoot 'build-standalone-installer.ps1'),

    [Parameter(ParameterSetName = 'Upgrade')]
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string]$CurrentVersion = '0.1.99',

    [Parameter(ParameterSetName = 'Upgrade')]
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string]$NextVersion = '0.1.100',

    [Parameter(ParameterSetName = 'Upgrade')]
    [switch]$PrecheckOnly,

    [string]$ScratchRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$env:GIT_TERMINAL_PROMPT = '0'
$env:GH_PROMPT_DISABLED = '1'
$odvgatewayUpgradeCode = '{B3C1FF26-5A1B-4D37-B106-A3058CF7ECB0}'

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

public static class ODVGatewayInstallerNativeMethods
{
    [DllImport("msi.dll", CharSet = CharSet.Unicode)]
    private static extern uint MsiEnumRelatedProducts(string upgradeCode, uint reserved, uint productIndex, StringBuilder productCode);

    public static string[] GetRelatedProducts(string upgradeCode)
    {
        var products = new List<string>();
        for (uint index = 0; ; index++)
        {
            var productCode = new StringBuilder(39);
            uint result = MsiEnumRelatedProducts(upgradeCode, 0, index, productCode);
            if (result == 259)
            {
                break;
            }
            if (result != 0)
            {
                throw new Win32Exception((int)result, "MsiEnumRelatedProducts failed with error " + result + ".");
            }
            products.Add(productCode.ToString());
        }
        return products.ToArray();
    }
}
'@

function Get-RelatedProductCodes {
    param([string]$UpgradeCode)

    return @([ODVGatewayInstallerNativeMethods]::GetRelatedProducts($UpgradeCode) | Sort-Object -Unique)
}

function Get-MsiProductCode {
    param([string]$Path)

    $installer = $null
    $database = $null
    $view = $null
    $record = $null
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $database = $installer.OpenDatabase($Path, 0)
        $view = $database.OpenView("SELECT ``Value`` FROM ``Property`` WHERE ``Property`` = 'ProductCode'")
        [void]$view.Execute()
        $record = $view.Fetch()
        if ($null -eq $record) {
            throw "MSI ProductCode was not found: $Path"
        }
        return [string]$record.StringData(1)
    }
    finally {
        if ($null -ne $record) {
            [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($record)
        }
        if ($null -ne $view) {
            [void]$view.Close()
            [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($view)
        }
        if ($null -ne $database) {
            [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($database)
        }
        if ($null -ne $installer) {
            [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($installer)
        }
    }
}

function ConvertTo-RelativePayloadPath {
    param([string]$Path)

    $normalized = $Path.Replace('\', '/')
    if ([string]::IsNullOrWhiteSpace($normalized) -or
        [System.IO.Path]::IsPathRooted($normalized) -or
        $normalized.StartsWith('/') -or
        @($normalized.Split('/') | Where-Object { $_ -eq '' -or $_ -eq '.' -or $_ -eq '..' }).Count -gt 0) {
        throw "Invalid relative payload path '$Path'."
    }
    return $normalized
}

function ConvertTo-PayloadGlobRegex {
    param([string]$Pattern)

    $escaped = [System.Text.RegularExpressions.Regex]::Escape($Pattern)
    $expression = $escaped.Replace('\*\*', '.*').Replace('\*', '[^/]*').Replace('\?', '[^/]')
    return [System.Text.RegularExpressions.Regex]::new(
        '^' + $expression + '$',
        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor
        [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function Read-AdminRules {
    param([string]$Path)

    $config = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    $shippedExact = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $adminExact = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $adminGlobs = New-Object 'System.Collections.Generic.List[regex]'

    foreach ($entry in @($config.files)) {
        $relativePath = ConvertTo-RelativePayloadPath -Path ([string]$entry.path)
        if ($entry.category -eq 'shipped-editable') {
            $shippedExact.Add($relativePath) | Out-Null
        }
        elseif ($entry.category -eq 'admin-created') {
            if ($relativePath.IndexOfAny([char[]]@('*', '?')) -ge 0) {
                $adminGlobs.Add((ConvertTo-PayloadGlobRegex -Pattern $relativePath)) | Out-Null
            }
            else {
                $adminExact.Add($relativePath) | Out-Null
            }
        }
        else {
            throw "Unsupported administrator-file category '$($entry.category)'."
        }
    }

    return [pscustomobject]@{
        Entries       = @($config.files)
        ShippedExact  = $shippedExact
        AdminExact    = $adminExact
        AdminGlobs    = $adminGlobs
    }
}

function Test-AdminOwnedPath {
    param(
        [string]$RelativePath,
        [object]$Rules,
        [System.Collections.Generic.HashSet[string]]$ShippedPaths
    )

    if ($Rules.ShippedExact.Contains($RelativePath) -or $Rules.AdminExact.Contains($RelativePath)) {
        return $true
    }

    # A glob only owns files absent from every release payload involved in the
    # test. This preserves shipped samples such as help/site/*.sample.html.
    if ($ShippedPaths.Contains($RelativePath)) {
        return $false
    }

    foreach ($glob in $Rules.AdminGlobs) {
        if ($glob.IsMatch($RelativePath)) {
            return $true
        }
    }
    return $false
}

function Expand-PayloadZip {
    param(
        [string]$ZipPath,
        [string]$Destination
    )

    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    Expand-Archive -LiteralPath $ZipPath -DestinationPath $Destination -Force
    return (Get-Item -LiteralPath $Destination).FullName
}

function Get-PayloadMap {
    param([string]$PayloadRoot)

    $map = New-Object 'System.Collections.Generic.Dictionary[string, object]' ([System.StringComparer]::OrdinalIgnoreCase)
    if (-not (Test-Path -LiteralPath $PayloadRoot -PathType Container)) {
        return $map
    }

    $root = (Get-Item -LiteralPath $PayloadRoot).FullName
    foreach ($file in @(Get-ChildItem -LiteralPath $root -Recurse -Force -File)) {
        $relativePath = [System.IO.Path]::GetRelativePath($root, $file.FullName).Replace('\', '/')
        $map[$relativePath] = [pscustomobject]@{
            FullName = $file.FullName
            Hash     = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
        }
    }
    return $map
}

function Compare-PayloadMaps {
    param(
        [System.Collections.Generic.Dictionary[string, object]]$Expected,
        [System.Collections.Generic.Dictionary[string, object]]$Actual,
        [object]$Rules = $null,
        [System.Collections.Generic.HashSet[string]]$ShippedPaths = $null,
        [switch]$ExcludeAdminFiles
    )

    $expectedPaths = New-Object 'System.Collections.Generic.List[string]'
    $actualPaths = New-Object 'System.Collections.Generic.List[string]'
    foreach ($path in $Expected.Keys) {
        if (-not $ExcludeAdminFiles -or -not (Test-AdminOwnedPath -RelativePath $path -Rules $Rules -ShippedPaths $ShippedPaths)) {
            $expectedPaths.Add($path) | Out-Null
        }
    }
    foreach ($path in $Actual.Keys) {
        if (-not $ExcludeAdminFiles -or -not (Test-AdminOwnedPath -RelativePath $path -Rules $Rules -ShippedPaths $ShippedPaths)) {
            $actualPaths.Add($path) | Out-Null
        }
    }

    $missing = @($expectedPaths | Where-Object { -not $Actual.ContainsKey($_) } | Sort-Object)
    $extra = @($actualPaths | Where-Object { -not $Expected.ContainsKey($_) } | Sort-Object)
    $mismatching = @($expectedPaths | Where-Object {
        $Actual.ContainsKey($_) -and $Expected[$_].Hash -ne $Actual[$_].Hash
    } | Sort-Object)

    return [pscustomobject]@{
        ExpectedCount = $expectedPaths.Count
        ActualCount   = $actualPaths.Count
        Missing       = $missing
        Extra         = $extra
        Mismatching   = $mismatching
        Passed        = ($missing.Count -eq 0 -and $extra.Count -eq 0 -and $mismatching.Count -eq 0)
    }
}

function Write-PayloadDifferences {
    param([object]$Comparison)

    foreach ($group in @(
        [pscustomobject]@{ Name = 'Missing'; Paths = @($Comparison.Missing) },
        [pscustomobject]@{ Name = 'Extra'; Paths = @($Comparison.Extra) },
        [pscustomobject]@{ Name = 'Mismatching'; Paths = @($Comparison.Mismatching) }
    )) {
        Write-Host "$($group.Name) files ($($group.Paths.Count)):"
        if ($group.Paths.Count -eq 0) {
            Write-Host '  <none>'
        }
        else {
            foreach ($path in $group.Paths) {
                Write-Host "  $path"
            }
        }
    }
}

function Invoke-MsiExec {
    param(
        [string[]]$Arguments,
        [string]$Description,
        [hashtable]$Properties = @{},
        [int[]]$SuccessExitCodes = @(0, 3010)
    )

    # msiexec expects PROPERTY="value", which ArgumentList would quote as
    # "PROPERTY=value" when the path contains spaces.
    $commandLine = foreach ($argument in $Arguments) {
        if ($argument -match '\s') { '"{0}"' -f $argument }
        else { $argument }
    }
    $propertyArguments = foreach ($property in $Properties.GetEnumerator()) {
        '{0}="{1}"' -f $property.Key, $property.Value
    }

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = 'msiexec.exe'
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.Arguments = (@($commandLine) + @($propertyArguments) + '/norestart') -join ' '

    $process = [System.Diagnostics.Process]::Start($startInfo)
    try {
        $process.WaitForExit()
        $exitCode = $process.ExitCode
    }
    finally {
        $process.Dispose()
    }

    Write-Host "$Description exit code: $exitCode"
    if ($exitCode -notin $SuccessExitCodes) {
        throw "$Description failed with exit code $exitCode."
    }
    if ($exitCode -eq 3010) {
        Write-Host 'The installer requested a restart; no restart was initiated.'
    }
}

function Add-TestResult {
    param(
        [System.Collections.Generic.List[object]]$Results,
        [string]$Name,
        [bool]$Passed,
        [string]$Details
    )

    $Results.Add([pscustomobject]@{
        Check   = $Name
        Result  = if ($Passed) { 'PASS' } else { 'FAIL' }
        Details = $Details
    }) | Out-Null
    Write-Host "$(if ($Passed) { 'PASS' } else { 'FAIL' }): $Name - $Details"
}

function Assert-Test {
    param(
        [System.Collections.Generic.List[object]]$Results,
        [string]$Name,
        [bool]$Condition,
        [string]$Details
    )

    Add-TestResult -Results $Results -Name $Name -Passed $Condition -Details $Details
    if (-not $Condition) {
        throw "Assertion failed: $Name. $Details"
    }
}

function Add-MarkerBytes {
    param(
        [string]$Path,
        [byte[]]$Marker
    )

    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
    try {
        $stream.Write($Marker, 0, $Marker.Length)
    }
    finally {
        $stream.Dispose()
    }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function New-AdministratorFiles {
    param(
        [string]$InstallRoot,
        [object]$Rules,
        [string]$Token,
        [System.Collections.Generic.List[object]]$States
    )

    $marker = [System.Text.Encoding]::ASCII.GetBytes("`r`nODV_ADMIN_TEST_$Token`r`n")
    $entryIndex = 0
    foreach ($entry in $Rules.Entries) {
        $entryIndex++
        $relativePath = ConvertTo-RelativePayloadPath -Path ([string]$entry.path)
        if ($entry.category -eq 'shipped-editable') {
            $targetPath = Join-Path $InstallRoot ($relativePath.Replace('/', '\'))
            if (-not (Test-Path -LiteralPath $targetPath -PathType Leaf)) {
                throw "Expected shipped-editable file was not installed: $relativePath"
            }
            $hash = Add-MarkerBytes -Path $targetPath -Marker $marker
        }
        elseif ($entry.category -eq 'admin-created') {
            if ($relativePath.IndexOfAny([char[]]@('*', '?')) -ge 0) {
                $wildcardIndex = $relativePath.IndexOfAny([char[]]@('*', '?'))
                $folderPrefix = $relativePath.Substring(0, $wildcardIndex).TrimEnd('/')
                if ([string]::IsNullOrEmpty($folderPrefix)) {
                    throw "Administrator glob must have a fixed parent folder: $relativePath"
                }
                $relativePath = $folderPrefix + "/odv-admin-test-$entryIndex-$Token.txt"
            }

            $targetPath = Join-Path $InstallRoot ($relativePath.Replace('/', '\'))
            if (Test-Path -LiteralPath $targetPath) {
                throw "Administrator test file already exists: $relativePath"
            }
            New-Item -ItemType Directory -Path (Split-Path -Parent $targetPath) -Force | Out-Null
            [System.IO.File]::WriteAllBytes($targetPath, $marker)
            $hash = (Get-FileHash -LiteralPath $targetPath -Algorithm SHA256).Hash
        }
        else {
            throw "Unsupported administrator-file category '$($entry.category)'."
        }

        $States.Add([pscustomobject]@{
            RelativePath = $relativePath
            FullName     = $targetPath
            Hash         = $hash
        }) | Out-Null
    }
}

function Assert-AdministratorFiles {
    param(
        [System.Collections.Generic.List[object]]$Results,
        [System.Collections.Generic.List[object]]$States,
        [string]$Name
    )

    $missing = New-Object 'System.Collections.Generic.List[string]'
    $changed = New-Object 'System.Collections.Generic.List[string]'
    foreach ($state in $States) {
        if (-not (Test-Path -LiteralPath $state.FullName -PathType Leaf)) {
            $missing.Add($state.RelativePath) | Out-Null
        }
        elseif ((Get-FileHash -LiteralPath $state.FullName -Algorithm SHA256).Hash -ne $state.Hash) {
            $changed.Add($state.RelativePath) | Out-Null
        }
    }

    $passed = ($missing.Count -eq 0 -and $changed.Count -eq 0)
    $details = "$($States.Count) files; missing=$($missing.Count); changed=$($changed.Count)"
    if ($missing.Count -gt 0) {
        $details += '; missing paths: ' + ($missing -join ', ')
    }
    if ($changed.Count -gt 0) {
        $details += '; changed paths: ' + ($changed -join ', ')
    }
    Assert-Test -Results $Results -Name $Name -Condition $passed -Details $details
}

function Resolve-UpgradeMsi {
    param(
        [string]$Version,
        [string]$ZipPath,
        [string]$OutputDirectory
    )

    New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
    & $BuildScript -PublishZip $ZipPath -Version $Version -OutputDirectory $OutputDirectory | Out-Host
    $msiPath = Join-Path $OutputDirectory "ODVGateway-$Version.msi"
    if (-not (Test-Path -LiteralPath $msiPath -PathType Leaf)) {
        throw "Build did not produce the expected MSI: $msiPath"
    }
    return $msiPath
}

function Build-SyntheticPublishZip {
    # Rebuilds the publish output and zip from the current source the same way
    # the release workflow does it. Used when the upgrade test is run without
    # an existing -PublishZip.
    param(
        [string]$RepositoryRoot,
        [string]$OutputDirectory
    )

    New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
    $publishRoot = Join-Path $OutputDirectory 'publish/ODVGateway'
    if (Test-Path -LiteralPath $publishRoot) {
        Remove-Item -LiteralPath $publishRoot -Recurse -Force
    }
    $projectPath = Join-Path $RepositoryRoot 'src/ODVGateway/ODVGateway.csproj'
    & dotnet publish $projectPath --configuration Release --output $publishRoot | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "dotnet publish failed with exit code $LASTEXITCODE."
    }
    $zipPath = Join-Path $OutputDirectory 'publish.zip'
    if (Test-Path -LiteralPath $zipPath) {
        Remove-Item -LiteralPath $zipPath -Force
    }
    $items = @(Get-ChildItem -LiteralPath $publishRoot -Force | ForEach-Object { $_.FullName })
    Compress-Archive -LiteralPath $items -DestinationPath $zipPath -CompressionLevel Optimal | Out-Null
    if (-not (Test-Path -LiteralPath $zipPath -PathType Leaf)) {
        throw "Synthetic publish zip was not created: $zipPath"
    }
    return $zipPath
}

function Write-ResultTable {
    param([System.Collections.Generic.List[object]]$Results)

    Write-Host ''
    Write-Host 'Test summary:'
    $Results | Format-Table -AutoSize | Out-String -Width 240 | Write-Host
}

if ($Mode -eq 'Upgrade') {
    $isElevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isElevated) {
        Write-Host 'NOT RUN: not elevated - upgrade test NOT run.'
        Write-Host 'Start this script in an elevated PowerShell 7 session. No elevation was attempted.'
        exit 10
    }

    # This check must stay before every MSI transaction: the test is allowed to
    # touch only products that it registers itself during this run.
    $relatedBeforeRun = @(Get-RelatedProductCodes -UpgradeCode $odvgatewayUpgradeCode)
    if ($relatedBeforeRun.Count -gt 0) {
        Write-Host "REFUSING: $($relatedBeforeRun.Count) product(s) related to UpgradeCode $odvgatewayUpgradeCode are already registered: $($relatedBeforeRun -join ', ')."
        Write-Host 'The upgrade test could upgrade or remove an existing installation. No MSI transaction was run. Exit code: 11.'
        exit 11
    }
    Write-Host "Related-product precheck: no registered product for UpgradeCode $odvgatewayUpgradeCode."
    if ($PrecheckOnly) {
        exit 0
    }
}

$repositoryRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
if ([string]::IsNullOrWhiteSpace($ScratchRoot)) {
    if (-not [string]::IsNullOrWhiteSpace($env:AO_JOB_SCRATCH)) {
        $ScratchRoot = Join-Path $env:AO_JOB_SCRATCH 'ODVGateway-installer-tests'
    }
    else {
        $ScratchRoot = Join-Path $repositoryRoot 'artifacts\standalone-installer-tests'
    }
}
$ScratchRoot = [System.IO.Path]::GetFullPath($ScratchRoot)
New-Item -ItemType Directory -Path $ScratchRoot -Force | Out-Null
$runRoot = Join-Path $ScratchRoot ('run-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $runRoot | Out-Null
Write-Host "Test run directory: $runRoot"

if ($Mode -eq 'Extract') {
    $resolvedMsi = (Resolve-Path -LiteralPath $MsiPath).Path
    $resolvedZip = (Resolve-Path -LiteralPath $PublishZip).Path
    $zipPayload = Expand-PayloadZip -ZipPath $resolvedZip -Destination (Join-Path $runRoot 'zip')
    $extractRoot = Join-Path $runRoot 'extracted'
    $logPath = Join-Path $runRoot 'msiexec-administrative-install.log'
    Invoke-MsiExec -Description 'Administrative installation' -Arguments @(
        '/a', $resolvedMsi,
        '/qn',
        '/l*v', $logPath
    ) -Properties @{ TARGETDIR = $extractRoot }

    # msiexec /a also copies the source MSI beside the administrative image.
    # The payload itself follows the package's ProgramFiles64Folder directory.
    $adminImagePayload = Join-Path $extractRoot 'PFiles64\ODVGateway'
    if (-not (Test-Path -LiteralPath $adminImagePayload -PathType Container)) {
        throw "Administrative image payload directory was not created: $adminImagePayload"
    }

    $expected = Get-PayloadMap -PayloadRoot $zipPayload
    $actual = Get-PayloadMap -PayloadRoot $adminImagePayload
    $unsignedComparison = Compare-PayloadMaps -Expected $expected -Actual $actual
    Write-Host ''
    Write-Host "Expected payload files: $($unsignedComparison.ExpectedCount)"
    Write-Host "Extracted payload files: $($unsignedComparison.ActualCount)"
    Write-PayloadDifferences -Comparison $unsignedComparison
    Write-Host "msiexec log: $logPath"

    $results = New-Object 'System.Collections.Generic.List[object]'
    $hasManifest = -not [string]::IsNullOrWhiteSpace($SignedFilesManifest)
    if (-not $hasManifest -and $unsignedComparison.Mismatching.Count -gt 0) {
        # Detect a sibling manifest that may have been written by a build run
        # with -Sign, then passed -MsiPath separately. The script always
        # honours an explicit -SignedFilesManifest when one is provided.
        $sibling = Join-Path (Split-Path -Parent $resolvedMsi) ([System.IO.Path]::GetFileNameWithoutExtension($resolvedMsi) + '.signed-files.json')
        if (Test-Path -LiteralPath $sibling -PathType Leaf) {
            $SignedFilesManifest = $sibling
            $hasManifest = $true
            Write-Host "Detected signed-files manifest next to MSI: $SignedFilesManifest"
        }
    }

    if (-not $hasManifest) {
        Add-TestResult -Results $results -Name 'Administrative extraction matches zip (unsigned)' -Passed $unsignedComparison.Passed -Details "expected=$($unsignedComparison.ExpectedCount); actual=$($unsignedComparison.ActualCount); missing=$($unsignedComparison.Missing.Count); extra=$($unsignedComparison.Extra.Count); mismatching=$($unsignedComparison.Mismatching.Count)"
        Write-ResultTable -Results $results
        if (-not $unsignedComparison.Passed) {
            exit 14
        }
        exit 0
    }

    if (-not (Test-Path -LiteralPath $SignedFilesManifest -PathType Leaf)) {
        Write-Host "Signed-files manifest was requested but not found: $SignedFilesManifest"
        exit 12
    }
    $manifest = @(Get-Content -LiteralPath $SignedFilesManifest -Raw | ConvertFrom-Json)
    $signedAfter = @{}
    foreach ($entry in $manifest) {
        $relativePath = [string]$entry.relativePath
        $status = [string]$entry.status
        if ($status -eq 'signed') {
            $signedAfter[$relativePath] = [string]$entry.sha256After
        }
    }
    Write-Host ''
    Write-Host "Signed-files manifest: $SignedFilesManifest"
    Write-Host "Files listed as signed: $($signedAfter.Count)"
    if ($signedAfter.Count -gt 0) {
        Write-Host 'Stated signed files:'
        foreach ($relativePath in ($signedAfter.Keys | Sort-Object)) {
            Write-Host "  $relativePath  (sha256After $($signedAfter[$relativePath]))"
        }
    }

    $unexpectedMismatching = New-Object 'System.Collections.Generic.List[string]'
    $signedFailures = New-Object 'System.Collections.Generic.List[string]'
    foreach ($relativePath in $unsignedComparison.Mismatching) {
        if (-not $signedAfter.ContainsKey($relativePath)) {
            $unexpectedMismatching.Add($relativePath) | Out-Null
            continue
        }
        $actualHash = $actual[$relativePath].Hash
        $expectedHash = $signedAfter[$relativePath]
        if ($actualHash -ne $expectedHash) {
            $signedFailures.Add("$relativePath expected=$expectedHash actual=$actualHash") | Out-Null
        }
    }
    $unusedSignedList = @($signedAfter.Keys | Where-Object { -not $unsignedComparison.Mismatching.Contains($_) } | Sort-Object)

    Assert-Test -Results $results -Name 'Only signed-files manifest bytes may differ' -Condition ($unexpectedMismatching.Count -eq 0) -Details "unexpected=$($unexpectedMismatching.Count)$(if ($unexpectedMismatching.Count -gt 0) { ': ' + ($unexpectedMismatching -join ', ') })"
    Assert-Test -Results $results -Name 'Extracted signed bytes match sha256After' -Condition ($signedFailures.Count -eq 0) -Details "failures=$($signedFailures.Count)$(if ($signedFailures.Count -gt 0) { ': ' + ($signedFailures -join '; ') })"
    Assert-Test -Results $results -Name 'Signed-files manifest matches observed differences' -Condition ($unusedSignedList.Count -eq 0) -Details "unused=$($unusedSignedList.Count)$(if ($unusedSignedList.Count -gt 0) { ': ' + ($unusedSignedList -join ', ') })"
    Assert-Test -Results $results -Name 'Administrative extraction file set matches zip' -Condition (($unsignedComparison.Missing.Count -eq 0) -and ($unsignedComparison.Extra.Count -eq 0)) -Details "missing=$($unsignedComparison.Missing.Count); extra=$($unsignedComparison.Extra.Count)"
    Write-ResultTable -Results $results

    $allPassed = -not ($results | Where-Object { $_.Result -eq 'FAIL' })
    if (-not $allPassed) {
        $firstFailure = @($results | Where-Object { $_.Result -eq 'FAIL' })[0].Check
        if ($firstFailure -eq 'Extracted signed bytes match sha256After') { exit 13 }
        exit 14
    }
    exit 0
}

$results = New-Object 'System.Collections.Generic.List[object]'
$adminStates = New-Object 'System.Collections.Generic.List[object]'
$installedMsi = $null
$testFailed = $false
$failureMessage = ''

try {
    $downloadRoot = Join-Path $runRoot 'downloads'
    New-Item -ItemType Directory -Path $downloadRoot -Force | Out-Null
    if (-not [string]::IsNullOrWhiteSpace($PublishZip)) {
        if (-not (Test-Path -LiteralPath $PublishZip -PathType Leaf)) {
            throw "Distribution zip was not found: $PublishZip"
        }
        $zipPath = (Resolve-Path -LiteralPath $PublishZip).Path
    }
    else {
        Write-Host 'No -PublishZip provided; rebuilding a synthetic zip from src/ODVGateway/ODVGateway.csproj.'
        $zipPath = Build-SyntheticPublishZip -RepositoryRoot $repositoryRoot -OutputDirectory (Join-Path $runRoot 'synthetic')
    }

    $currentMsi = Resolve-UpgradeMsi -Version $CurrentVersion -ZipPath $zipPath -OutputDirectory (Join-Path $runRoot 'current-msi')
    $nextMsi = Resolve-UpgradeMsi -Version $NextVersion -ZipPath $zipPath -OutputDirectory (Join-Path $runRoot 'next-msi')

    $payloadRoot = Expand-PayloadZip -ZipPath $zipPath -Destination (Join-Path $runRoot 'zip')
    $payloadMap = Get-PayloadMap -PayloadRoot $payloadRoot
    $shippedPaths = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($path in $payloadMap.Keys) { $shippedPaths.Add($path) | Out-Null }
    $rules = Read-AdminRules -Path (Join-Path $PSScriptRoot 'standalone-installer-admin-files.json')
    $token = [Guid]::NewGuid().ToString('N')

    # Install N and put every configured administrator file into an edited state.
    $installRoot = Join-Path $runRoot 'upgrade-install'
    Invoke-MsiExec -Description 'Install current MSI' -Arguments @(
        '/i', $currentMsi,
        '/qn',
        '/l*v', (Join-Path $runRoot 'current-install.log')
    ) -Properties @{ INSTALLFOLDER = $installRoot }
    $installedMsi = $currentMsi
    New-AdministratorFiles -InstallRoot $installRoot -Rules $rules -Token $token -States $adminStates
    Assert-AdministratorFiles -Results $results -States $adminStates -Name 'Administrator test files created'

    Invoke-MsiExec -Description 'Upgrade to next MSI' -Arguments @(
        '/i', $nextMsi,
        '/qn',
        '/l*v', (Join-Path $runRoot 'next-upgrade.log')
    ) -Properties @{ INSTALLFOLDER = $installRoot }
    $installedMsi = $nextMsi
    Assert-AdministratorFiles -Results $results -States $adminStates -Name 'Upgrade preserves administrator files'

    Invoke-MsiExec -Description 'Repair upgraded MSI' -Arguments @(
        '/fa', $nextMsi,
        '/qn',
        '/l*v', (Join-Path $runRoot 'next-repair.log')
    )
    Assert-AdministratorFiles -Results $results -States $adminStates -Name 'Repair preserves administrator files'

    Invoke-MsiExec -Description 'Uninstall upgraded MSI' -Arguments @(
        '/x', $nextMsi,
        '/qn',
        '/l*v', (Join-Path $runRoot 'next-uninstall.log')
    )
    $installedMsi = $null
    Assert-AdministratorFiles -Results $results -States $adminStates -Name 'Uninstall preserves administrator files'

    $remainingMap = Get-PayloadMap -PayloadRoot $installRoot
    $remainingApplicationFiles = @($remainingMap.Keys | Where-Object {
        -not (Test-AdminOwnedPath -RelativePath $_ -Rules $rules -ShippedPaths $shippedPaths)
    } | Sort-Object)
    Assert-Test -Results $results -Name 'Uninstall removes all non-administrator files' -Condition ($remainingApplicationFiles.Count -eq 0) -Details "remaining=$($remainingApplicationFiles.Count)$(if ($remainingApplicationFiles.Count -gt 0) { ': ' + ($remainingApplicationFiles -join ', ') })"
}
catch {
    $testFailed = $true
    $failureMessage = $_.Exception.Message
    Write-Host "FAIL: $failureMessage"
}
finally {
    if ($null -ne $installedMsi) {
        try {
            Invoke-MsiExec -Description 'Finally uninstall' -Arguments @(
                '/x', $installedMsi,
                '/qn',
                '/l*v', (Join-Path $runRoot 'finally-uninstall.log')
            )
            Add-TestResult -Results $results -Name 'Finally uninstall' -Passed $true -Details 'Installed test product removed'
        }
        catch {
            $testFailed = $true
            $failureMessage = $_.Exception.Message
            Add-TestResult -Results $results -Name 'Finally uninstall' -Passed $false -Details $failureMessage
        }
    }

    try {
        $relatedAfterCleanup = @(Get-RelatedProductCodes -UpgradeCode $odvgatewayUpgradeCode)
        $noRelatedProductRemains = $relatedAfterCleanup.Count -eq 0
        Add-TestResult -Results $results -Name 'No related product remains after cleanup' -Passed $noRelatedProductRemains -Details "count=$($relatedAfterCleanup.Count); products=$($relatedAfterCleanup -join ', ')"
        if (-not $noRelatedProductRemains) {
            $testFailed = $true
            if ([string]::IsNullOrEmpty($failureMessage)) {
                $failureMessage = "Related product(s) remain registered after cleanup: $($relatedAfterCleanup -join ', ')."
            }
        }
    }
    catch {
        $testFailed = $true
        if ([string]::IsNullOrEmpty($failureMessage)) {
            $failureMessage = $_.Exception.Message
        }
        Add-TestResult -Results $results -Name 'No related product remains after cleanup' -Passed $false -Details $_.Exception.Message
    }
}

Write-Host "Test run directory and msiexec logs: $runRoot"
Write-ResultTable -Results $results
if ($testFailed) {
    Write-Host "Upgrade test FAILED: $failureMessage"
    exit 1
}

Write-Host 'Upgrade test PASSED.'
exit 0
