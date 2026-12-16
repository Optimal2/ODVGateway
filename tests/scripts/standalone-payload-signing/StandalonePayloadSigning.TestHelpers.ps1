<#
.SYNOPSIS
    Shared fixture code for the standalone payload signing suites.

.DESCRIPTION
    Dot-sourced from BeforeAll (Pester 6 runs every container in a separate
    session state where file-scope functions are not visible). Generates all
    mock sign scripts at test runtime under caller-owned temp directories, so
    no mock script file ever lives under tests/ (the canonical runner only
    accepts *.Tests.ps1 suites and *.TestHelpers.ps1 helpers).
#>

function Get-SigningRepoRoot {
    return [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
}

function Get-SigningScriptPath {
    return (Join-Path (Get-SigningRepoRoot) 'scripts\sign-standalone-payload.ps1')
}

function Get-SigningScriptFunction {
    # Loads one function from the signing script by AST without running the
    # script, so unit tests can exercise the pure predicates in isolation.
    param(
        [Parameter(Mandatory = $true)][string]$Name
    )

    $path = Get-SigningScriptPath
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
    $function = $ast.Find({ param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq $Name
    }, $true)
    if ($null -eq $function) {
        throw "Function '$Name' was not found in $path."
    }
    return [scriptblock]::Create($function.Extent.Text)
}

function Get-SigningFixtureSource {
    # Returns a local binary whose renamed copy verifies as Valid, so the
    # payload fixture carries real signatures without any real signing.
    $candidates = @()
    $pwshCommand = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue
    if ($null -ne $pwshCommand) {
        $candidates += $pwshCommand.Source
    }
    $candidates += (Join-Path $PSHOME 'pwsh.exe')
    if (-not [string]::IsNullOrWhiteSpace($env:SystemRoot)) {
        $candidates += (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
    }

    $probeDir = Join-Path ([System.IO.Path]::GetTempPath()) ('odvgw-signprobe-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $probeDir -Force | Out-Null
    try {
        foreach ($candidate in @($candidates | Select-Object -Unique)) {
            if ([string]::IsNullOrWhiteSpace($candidate) -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
                continue
            }
            $probe = Join-Path $probeDir 'Probe.dll'
            Copy-Item -LiteralPath $candidate -Destination $probe -Force
            if ((Get-AuthenticodeSignature -LiteralPath $probe).Status -eq 'Valid') {
                return $candidate
            }
        }
    }
    finally {
        Remove-Item -LiteralPath $probeDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    throw 'No local binary candidate verified as Valid; cannot build the payload fixture.'
}

function New-SigningPayloadFixture {
    # Builds a payload directory: first-party files are renamed copies of a
    # binary that verifies as Valid; the rest is unsigned third-party noise.
    # The nested sub/ODVGateway.dll copy exists to prove that only payload-
    # root files are signed (it must stay untouched). Returns a hashtable
    # with PayloadDirectory, FirstParty (all full paths), RootFirstParty,
    # NestedFirstParty, ThirdParty (full paths) and Hashes (path -> SHA-256
    # before the run).
    param(
        [Parameter(Mandatory = $true)][string]$PayloadDirectory,
        [Parameter(Mandatory = $true)][string]$SignedSource
    )

    $nested = Join-Path $PayloadDirectory 'sub'
    New-Item -ItemType Directory -Path $nested -Force | Out-Null
    $rootFirstParty = @(
        (Join-Path $PayloadDirectory 'ODVGateway.dll'),
        (Join-Path $PayloadDirectory 'ODVGateway.exe')
    )
    $nestedFirstParty = @(
        (Join-Path $nested 'ODVGateway.dll')
    )
    $firstParty = @($rootFirstParty + $nestedFirstParty)
    foreach ($target in $firstParty) {
        Copy-Item -LiteralPath $SignedSource -Destination $target -Force
    }

    $thirdDll = Join-Path $PayloadDirectory 'ThirdParty.dll'
    $bytes = New-Object 'byte[]' 2048
    (New-Object System.Random(42)).NextBytes($bytes)
    [System.IO.File]::WriteAllBytes($thirdDll, $bytes)
    $thirdNested = Join-Path $nested 'runtime-helper.dll'
    [System.IO.File]::WriteAllBytes($thirdNested, $bytes)
    $config = Join-Path $PayloadDirectory 'appsettings.json'
    '{ "Logging": { "LogLevel": { "Default": "Information" } } }' | Set-Content -LiteralPath $config -Encoding UTF8
    $thirdParty = @($thirdDll, $thirdNested, $config)

    $hashes = @{}
    foreach ($file in @($firstParty + $thirdParty)) {
        $hashes[$file] = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
        if ((Get-AuthenticodeSignature -LiteralPath $file).Status -ne 'Valid' -and $firstParty -contains $file) {
            throw "Fixture file '$file' does not verify as Valid."
        }
    }

    return @{
        PayloadDirectory = $PayloadDirectory
        FirstParty       = $firstParty
        RootFirstParty   = $rootFirstParty
        NestedFirstParty = $nestedFirstParty
        ThirdParty       = $thirdParty
        Hashes           = $hashes
    }
}

function Invoke-SigningScriptFresh {
    # Runs scripts/sign-standalone-payload.ps1 in a fresh child pwsh process
    # and returns its exit code plus combined output. A fresh process is
    # required because the script ends with an explicit exit code (0 on
    # success, 3 when signing is not configured with -RequireSignature),
    # which would end the Pester host when invoked in-process.
    param(
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [Parameter(Mandatory = $true)][string]$PayloadDirectory,
        [string]$SignScript = '',
        [string]$SignedListPath = '',
        [switch]$RequireSignature
    )

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = 'pwsh'
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.ArgumentList.Add('-NoProfile')
    $startInfo.ArgumentList.Add('-NonInteractive')
    $startInfo.ArgumentList.Add('-File')
    $startInfo.ArgumentList.Add($ScriptPath)
    $startInfo.ArgumentList.Add('-PayloadDirectory')
    $startInfo.ArgumentList.Add($PayloadDirectory)
    if (-not [string]::IsNullOrWhiteSpace($SignScript)) {
        $startInfo.ArgumentList.Add('-SignScript')
        $startInfo.ArgumentList.Add($SignScript)
    }
    if (-not [string]::IsNullOrWhiteSpace($SignedListPath)) {
        $startInfo.ArgumentList.Add('-SignedListPath')
        $startInfo.ArgumentList.Add($SignedListPath)
    }
    if ($RequireSignature) {
        $startInfo.ArgumentList.Add('-RequireSignature')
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

function Write-MockSignScript {
    # Writes a mock signing helper. Modes: RecordOnly appends
    # "<path>|<pattern>" lines to LogPath; NotConfigured reports the same
    # "not configured" message as the real helper; Failing throws.
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][ValidateSet('RecordOnly', 'NotConfigured', 'Failing')][string]$Mode,
        [string]$LogPath = ''
    )

    $body = ''
    if ($Mode -eq 'RecordOnly') {
        $body = @'
foreach ($item in $Path) {
    Add-Content -LiteralPath $env:SIGN_MOCK_LOG -Value ("$item|$($IncludePattern -join ';')")
}
exit 0
'@
    }
    elseif ($Mode -eq 'NotConfigured') {
        $body = @'
Write-Host 'Trusted Signing is not configured; skipping code signing for this run.'
exit 0
'@
    }
    else {
        $body = "throw 'Mock signing failure.'"
    }

    $header = @'
param(
    [string[]]$Path,
    [string[]]$IncludePattern,
    [switch]$SkipIfUnconfigured
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
'@
    $content = $header + "`r`n" + $body
    $content | Set-Content -LiteralPath $Path -Encoding UTF8
}
