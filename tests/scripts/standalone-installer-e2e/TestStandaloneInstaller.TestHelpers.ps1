<#
.SYNOPSIS
    Shared harness for tests/scripts/standalone-installer-e2e/*.Tests.ps1.

.DESCRIPTION
    Dot-sourced from BeforeAll (Pester 6 runs every container in its own session
    state where file-scope functions are not visible). The helpers cover:

    - a fast synthetic-publish-zip generator that keeps the WiX build under a
      second on a warm restore;
    - a Build-StandaloneInstaller wrapper that hides the pwsh sub-process
      plumbing;
    - a Test-StandaloneInstaller wrapper that runs scripts/test-standalone-
      installer.ps1 in Extract mode against a built MSI and returns its exit
      code plus everything it printed;
    - a one-shot "can the pinned WiX SDK be restored here" probe so the suite
      skips cleanly when the build host has no NuGet connectivity, instead of
      failing.

    The script under test is scripts/test-standalone-installer.ps1, in turn
    built around scripts/build-standalone-installer.ps1. Tests invoke them
    with a fresh per-run output directory under $env:AO_JOB_SCRATCH
    (preferred) or the repository's git-ignored artifacts/standalone-installer-
    e2e/ directory (fallback). No run directory is ever reused.
#>

$tsiRepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
$tsiBuildScript = Join-Path $tsiRepoRoot 'scripts\build-standalone-installer.ps1'
$tsiTestScript = Join-Path $tsiRepoRoot 'scripts\test-standalone-installer.ps1'
$tsiWixProject = Join-Path $tsiRepoRoot 'installer\ODVGateway.Installer.wixproj'
$tsiAdminFileConfig = Join-Path $tsiRepoRoot 'scripts\standalone-installer-admin-files.json'

function Get-TsiTestRoot {
    if (-not [string]::IsNullOrWhiteSpace($env:AO_JOB_SCRATCH)) {
        return (Join-Path $env:AO_JOB_SCRATCH 'ODVGateway-installer-e2e-tests')
    }
    return (Join-Path $tsiRepoRoot 'artifacts\standalone-installer-e2e-tests')
}

function New-TsiRunDirectory {
    param([string]$Label)

    $parent = Get-TsiTestRoot
    New-Item -ItemType Directory -Path $parent -Force | Out-Null
    $safeLabel = if ([string]::IsNullOrWhiteSpace($Label)) { 'run' } else { $Label }
    $dir = Join-Path $parent ($safeLabel + '-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    return (Resolve-Path -LiteralPath $dir).Path
}

function New-TsiSyntheticPublishZip {
    # Mirrors the synthetic zip used by tests/scripts/standalone-installer/
    # BuildStandaloneInstaller.TestHelpers.ps1 but lives in this helpers file
    # so the e2e suite owns its fixture: the synthetic payload always
    # includes the two shipped-editable files web.config and appsettings.json
    # the admin-file inventory recognises, plus appsettings.Development.json
    # as an ordinary application file, because the extraction comparison
    # test covers every zip file.
    param(
        [string]$Destination,
        [int]$FileCount = 6,
        [int]$BinaryByteCount = 1024
    )

    $payloadRoot = Join-Path $Destination 'payload'
    New-Item -ItemType Directory -Path $payloadRoot -Force | Out-Null

    @(
        @{ Path = 'web.config'; Content = "<configuration><system.webServer><handlers><add name=`"aspNetCore`" path=`"*`" verb=`"*`" modules=`"AspNetCoreModuleV2`" /></handlers></system.webServer></configuration>`n" },
        @{ Path = 'appsettings.json'; Content = "{`"Logging`":{`"LogLevel`":{`"Default`":`"Information`"}},`"ODVGateway`":{}}" + "`n" },
        @{ Path = 'appsettings.Development.json'; Content = "{`"ODVGateway`":{`"openDocViewerDistPath`":`"../../OpenDocViewer/dist`"}}" + "`n" }
    ) | ForEach-Object {
        $full = Join-Path $payloadRoot $_.Path
        [System.IO.File]::WriteAllText($full, $_.Content, [System.Text.UTF8Encoding]::new($false))
    }

    $subDir = Join-Path $payloadRoot 'Logs'
    New-Item -ItemType Directory -Path $subDir -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $subDir 'README.txt'), "Synthetic gateway payload`n")

    $binaryPath = Join-Path $payloadRoot 'ODVGateway.bin'
    $bytes = New-Object 'byte[]' $BinaryByteCount
    for ($i = 0; $i -lt $BinaryByteCount; $i++) {
        $bytes[$i] = [byte](($i * 31 + 7) -band 0xFF)
    }
    [System.IO.File]::WriteAllBytes($binaryPath, $bytes)

    $extra = $FileCount - (Get-ChildItem -LiteralPath $payloadRoot -Recurse -File).Count
    for ($i = 0; $i -lt $extra; $i++) {
        [System.IO.File]::WriteAllText((Join-Path $payloadRoot ('extra-' + $i + '.txt')), ('extra-' + $i))
    }

    $zipPath = Join-Path $Destination 'publish.zip'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($payloadRoot, $zipPath)
    return $zipPath
}

function Invoke-TsiBuildScript {
    param(
        [string]$PublishZip,
        [string]$Version,
        [string]$OutputDirectory,
        [hashtable]$ExtraParameters = @{}
    )

    $arguments = [ordered]@{
        PublishZip      = $PublishZip
        Version         = $Version
        OutputDirectory = $OutputDirectory
    }
    foreach ($key in $ExtraParameters.Keys) {
        $arguments[$key] = $ExtraParameters[$key]
    }

    $switchNames = @('Sign', 'RequireSignature')
    $argumentList = [System.Collections.Generic.List[string]]::new()
    foreach ($key in $arguments.Keys) {
        if ($key -in $switchNames) {
            if ($arguments[$key]) {
                $argumentList.Add('-' + $key)
            }
            continue
        }
        $argumentList.Add('-' + $key)
        $argumentList.Add([string]$arguments[$key])
    }

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = 'pwsh'
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.ArgumentList.Add('-NoProfile')
    $startInfo.ArgumentList.Add('-NonInteractive')
    $startInfo.ArgumentList.Add('-File')
    $startInfo.ArgumentList.Add($tsiBuildScript)
    foreach ($item in $argumentList) {
        $startInfo.ArgumentList.Add($item)
    }

    $process = [System.Diagnostics.Process]::Start($startInfo)
    try {
        $stdout = $process.StandardOutput.ReadToEnd()
        $stderr = $process.StandardError.ReadToEnd()
        $process.WaitForExit()

        $outputBuffer = New-Object 'System.Text.StringBuilder'
        if (-not [string]::IsNullOrEmpty($stdout)) { [void]$outputBuffer.AppendLine($stdout.TrimEnd()) }
        if (-not [string]::IsNullOrEmpty($stderr)) { [void]$outputBuffer.AppendLine($stderr.TrimEnd()) }

        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Output   = $outputBuffer.ToString().TrimEnd()
        }
    }
    finally {
        $process.Dispose()
    }
}

function Invoke-TsiExtractTest {
    param(
        [string]$MsiPath,
        [string]$PublishZip,
        [string]$SignedFilesManifest = '',
        [string]$OutputDirectory = ''
    )

    $arguments = [System.Collections.Generic.List[string]]::new()
    $arguments.Add('-Mode'); $arguments.Add('Extract')
    $arguments.Add('-MsiPath'); $arguments.Add($MsiPath)
    $arguments.Add('-PublishZip'); $arguments.Add($PublishZip)
    if (-not [string]::IsNullOrWhiteSpace($SignedFilesManifest)) {
        $arguments.Add('-SignedFilesManifest'); $arguments.Add($SignedFilesManifest)
    }
    if (-not [string]::IsNullOrWhiteSpace($OutputDirectory)) {
        $arguments.Add('-ScratchRoot'); $arguments.Add($OutputDirectory)
    }

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = 'pwsh'
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.ArgumentList.Add('-NoProfile')
    $startInfo.ArgumentList.Add('-NonInteractive')
    $startInfo.ArgumentList.Add('-File')
    $startInfo.ArgumentList.Add($tsiTestScript)
    foreach ($item in $arguments) {
        $startInfo.ArgumentList.Add($item)
    }

    $process = [System.Diagnostics.Process]::Start($startInfo)
    try {
        $stdout = $process.StandardOutput.ReadToEnd()
        $stderr = $process.StandardError.ReadToEnd()
        $process.WaitForExit()

        $outputBuffer = New-Object 'System.Text.StringBuilder'
        if (-not [string]::IsNullOrEmpty($stdout)) { [void]$outputBuffer.AppendLine($stdout.TrimEnd()) }
        if (-not [string]::IsNullOrEmpty($stderr)) { [void]$outputBuffer.AppendLine($stderr.TrimEnd()) }

        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Output   = $outputBuffer.ToString().TrimEnd()
        }
    }
    finally {
        $process.Dispose()
    }
}

function Test-TsiWixSdkRestorable {
    try {
        $restoreOutput = & dotnet restore $tsiWixProject 2>&1
        $restoreExit = $LASTEXITCODE
        if ($restoreExit -ne 0) {
            return [pscustomobject]@{
                Restorable = $false
                Reason     = "dotnet restore against $($tsiWixProject) failed with exit $restoreExit; WiX SDK 5.0.2 is not available."
                Output     = ($restoreOutput | Out-String).TrimEnd()
            }
        }
        return [pscustomobject]@{
            Restorable = $true
            Reason     = ''
            Output     = ''
        }
    }
    catch {
        return [pscustomobject]@{
            Restorable = $false
            Reason     = "dotnet restore against $($tsiWixProject) threw: $($_.Exception.Message)"
            Output     = ''
        }
    }
}
