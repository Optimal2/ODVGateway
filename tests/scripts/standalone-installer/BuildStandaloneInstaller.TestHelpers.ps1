<#
.SYNOPSIS
    Shared harness for tests/scripts/standalone-installer/BuildStandaloneInstaller.Tests.ps1.

.DESCRIPTION
    Dot-sourced from the suite's BeforeDiscovery and BeforeAll blocks, because
    Pester 6 runs every container in its own session state where file-scope
    functions and variables are not visible.

    The helpers cover:

    - a fast synthetic-publish-zip generator that keeps the WiX build under a
      second on a warm restore;
    - the msiexec /a wrapper used to extract an MSI payload for byte-comparison;
    - a payload-map builder and comparison matcher used by the extraction test
      and the run-the-real-MSI extraction step in the report;
    - a one-shot "can the pinned WiX SDK be restored here" probe so the suite
      skips cleanly when the build host has no NuGet connectivity, instead of
      failing.

    The build script under test is
    scripts/build-standalone-installer.ps1. Tests invoke it with a fresh
    per-run output directory under $env:AO_JOB_SCRATCH (preferred) or the
    repository's git-ignored artifacts/standalone-installer-tests/ directory
    (fallback). The test never reuses a run directory across Pester calls.
#>

$bsiRepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
$bsiBuildScript = Join-Path $bsiRepoRoot 'scripts\build-standalone-installer.ps1'
$bsiWixProject = Join-Path $bsiRepoRoot 'installer\ODVGateway.Installer.wixproj'
$bsiAdminFileConfig = Join-Path $bsiRepoRoot 'scripts\standalone-installer-admin-files.json'

function Get-BsiTestRoot {
    if (-not [string]::IsNullOrWhiteSpace($env:AO_JOB_SCRATCH)) {
        return (Join-Path $env:AO_JOB_SCRATCH 'ODVGateway-installer-tests')
    }
    return (Join-Path $bsiRepoRoot 'artifacts\standalone-installer-tests')
}

function New-BsiRunDirectory {
    param([string]$Label)

    $parent = Get-BsiTestRoot
    New-Item -ItemType Directory -Path $parent -Force | Out-Null
    $safeLabel = if ([string]::IsNullOrWhiteSpace($Label)) { 'run' } else { $Label }
    $dir = Join-Path $parent ($safeLabel + '-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    return (Resolve-Path -LiteralPath $dir).Path
}

function New-SyntheticPublishZip {
    param(
        [string]$Destination,
        [int]$FileCount = 6,
        [int]$BinaryByteCount = 1024
    )

    $payloadRoot = Join-Path $Destination 'payload'
    New-Item -ItemType Directory -Path $payloadRoot -Force | Out-Null

    # Three shipped-editable files the admin-file inventory recognises.
    @(
        @{ Path = 'web.config'; Content = "<configuration><system.webServer><handlers><add name=`"aspNetCore`" path=`"*`" verb=`"*`" modules=`"AspNetCoreModuleV2`" /></handlers></system.webServer></configuration>`n" },
        @{ Path = 'appsettings.json'; Content = "{`"Logging`":{`"LogLevel`":{`"Default`":`"Information`"}},`"ODVGateway`":{}}" + "`n" },
        @{ Path = 'appsettings.Development.json'; Content = "{`"ODVGateway`":{`"openDocViewerDistPath`":`"../../OpenDocViewer/dist`"}}" + "`n" }
    ) | ForEach-Object {
        $full = Join-Path $payloadRoot $_.Path
        [System.IO.File]::WriteAllText($full, $_.Content, [System.Text.UTF8Encoding]::new($false))
    }

    # A small directory with a couple of plain-text payload files.
    $subDir = Join-Path $payloadRoot 'Logs'
    New-Item -ItemType Directory -Path $subDir -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $subDir 'README.txt'), "Synthetic gateway payload`n")

    # One binary file with deterministic bytes so SHA-256 comparison has something
    # other than ASCII to check.
    $binaryPath = Join-Path $payloadRoot 'ODVGateway.bin'
    $bytes = New-Object 'byte[]' $BinaryByteCount
    for ($i = 0; $i -lt $BinaryByteCount; $i++) {
        $bytes[$i] = [byte](($i * 31 + 7) -band 0xFF)
    }
    [System.IO.File]::WriteAllBytes($binaryPath, $bytes)

    # Add a few more distinct files until FileCount is reached. These are
    # ordinary application files (not shipped-editable, not admin-created) so
    # they exercise the default Component path.
    $extra = $FileCount - (Get-ChildItem -LiteralPath $payloadRoot -Recurse -File).Count
    for ($i = 0; $i -lt $extra; $i++) {
        [System.IO.File]::WriteAllText((Join-Path $payloadRoot ('extra-' + $i + '.txt')), ('extra-' + $i))
    }

    $zipPath = Join-Path $Destination 'publish.zip'
    # Compress-Archive preserves directory structure when the input is a single
    # directory tree. Passing a list of FileInfo objects flattens the entries
    # to the archive root, which would lose the subdirectory that the build
    # script is supposed to keep.
    [System.IO.Compression.ZipFile]::CreateFromDirectory($payloadRoot, $zipPath)
    return $zipPath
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
        [System.Collections.Generic.Dictionary[string, object]]$Actual
    )

    $missing = @($Expected.Keys | Where-Object { -not $Actual.ContainsKey($_) } | Sort-Object)
    $extra = @($Actual.Keys | Where-Object { -not $Expected.ContainsKey($_) } | Sort-Object)
    $mismatching = @($Expected.Keys | Where-Object {
        $Actual.ContainsKey($_) -and $Expected[$_].Hash -ne $Actual[$_].Hash
    } | Sort-Object)

    return [pscustomobject]@{
        ExpectedCount = $Expected.Count
        ActualCount   = $Actual.Count
        Missing       = $missing
        Extra         = $extra
        Mismatching   = $mismatching
        Passed        = ($missing.Count -eq 0 -and $extra.Count -eq 0 -and $mismatching.Count -eq 0)
    }
}

function Invoke-BsiBuildScript {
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

    # The build script declares several [switch] parameters (-Sign,
    # -RequireSignature). When the test passes $true for a switch, the value
    # must travel as a bare flag, not as the string "True" (which the
    # parameter binder rejects). Booleans/false are dropped; everything else
    # becomes "-Key Value".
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

    $tempOutput = [System.IO.Path]::GetTempFileName()
    try {
        $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
        $startInfo.FileName = 'pwsh'
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        # ProcessStartInfo.ArgumentList preserves argument boundaries regardless
        # of whitespace or punctuation in values. Joining into a single Arguments
        # string made Windows path colons ambiguous for the parameter binder.
        $startInfo.ArgumentList.Add('-NoProfile')
        $startInfo.ArgumentList.Add('-NonInteractive')
        $startInfo.ArgumentList.Add('-File')
        $startInfo.ArgumentList.Add($bsiBuildScript)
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
    finally {
        if (Test-Path -LiteralPath $tempOutput) {
            Remove-Item -LiteralPath $tempOutput -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-MsiexecAdminExtract {
    param(
        [string]$MsiPath,
        [string]$TargetDirectory,
        [string]$LogPath
    )

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = 'msiexec.exe'
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.Arguments = '/a "{0}" /qn /l*v "{1}" TARGETDIR="{2}"' -f $MsiPath, $LogPath, $TargetDirectory

    $process = [System.Diagnostics.Process]::Start($startInfo)
    try {
        $process.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            LogPath  = $LogPath
        }
    }
    finally {
        $process.Dispose()
    }
}

function Get-BsiAdminImagePayloadRoot {
    # msiexec /a mirrors ProgramFiles64Folder into <TARGETDIR>\PFiles64\<product name>.
    # The Package element names the product "ODVGateway".
    param([string]$TargetDirectory)

    return (Join-Path $TargetDirectory 'PFiles64\ODVGateway')
}

function Test-BsiWixSdkRestorable {
    # dotnet restore against the .wixproj downloads the pinned WixToolset.Sdk
    # 5.0.2 NuGet. The job's NuGet feed may be offline; a quick probe avoids
    # failing every MSI assertion with the same network error.
    try {
        $restoreOutput = & dotnet restore $bsiWixProject 2>&1
        $restoreExit = $LASTEXITCODE
        if ($restoreExit -ne 0) {
            return [pscustomobject]@{
                Restorable = $false
                Reason     = "dotnet restore against $($bsiWixProject) failed with exit $restoreExit; WiX SDK 5.0.2 is not available."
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
            Reason     = "dotnet restore against $($bsiWixProject) threw: $($_.Exception.Message)"
            Output     = ''
        }
    }
}

function Get-BsiScriptParameterNames {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($bsiBuildScript, [ref]$null, [ref]$null)
    if ($null -eq $ast.ParamBlock) {
        return @()
    }
    return @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
}

function Invoke-BsiScriptFunction {
    param(
        [string]$FunctionName,
        [hashtable]$Arguments
    )

    $ast = [System.Management.Automation.Language.Parser]::ParseFile($bsiBuildScript, [ref]$null, [ref]$null)
    $functionAst = $ast.Find({ param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq $FunctionName
    }, $true)
    if ($null -eq $functionAst) {
        throw "Function '$FunctionName' was not found in $bsiBuildScript."
    }

    # Dot-source the function definition into the caller's scope so the call
    # below can resolve Assert-MsiVersion. & $sb executes the definition in
    # a child scope and the function never becomes visible to the caller.
    . ([scriptblock]::Create($functionAst.Extent.Text))

    # Bind named arguments through $args so -Value '0.1.46' stays a named pair
    # and never collapses into a single positional token. Splatting the
    # hashtable directly would also work, but named-only binding makes the
    # call deterministic regardless of hashtable key order.
    $namedArguments = @{}
    foreach ($key in $Arguments.Keys) {
        $namedArguments[$key] = $Arguments[$key]
    }
    return & $FunctionName @namedArguments
}
