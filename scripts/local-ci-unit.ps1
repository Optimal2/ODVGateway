#Requires -Version 5.1
# Step 2 of local-ci.ps1. The caller clears the owned results directory first.
param(
    [Parameter(Mandatory)][string]$Root,
    [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][string]$Configuration,
    [Parameter(Mandatory)][string]$ResultsDirectory
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Get-UnitRemainder {
    # Null means run the whole project. Only an explicit empty filter skips it.
    if (-not $env:LOCAL_CI_OFFLOAD -or $null -ne $env:GITHUB_ACTIONS) { return $null }

    $null = New-Item -ItemType Directory -Path $ResultsDirectory -Force
    $PSNativeCommandUseErrorActionPreference = $false
    & python $env:LOCAL_CI_OFFLOAD $Root $ResultsDirectory | Out-Host
    if ($LASTEXITCODE -eq 3) {
        Write-Host 'No remote tests started. Running all unit tests locally.'
        return $null
    }
    if ($LASTEXITCODE -ne 0) { throw "Unit test adapter exited with code $LASTEXITCODE." }

    $json = [IO.File]::ReadAllText((Join-Path $ResultsDirectory 'offload.json'))
    # Check the single-project envelope before decoding. ConvertFrom-Json alone
    # can unwrap a singleton array or silently keep the last duplicate key.
    $jsonString = '"(?:[^\x00-\x1f"\\]|\\.)*"'
    $entry = '"ODVGateway\.Tests"\s*:\s*' + $jsonString
    if ($json -cnotmatch ('^\s*\{\s*"projects"\s*:\s*\{\s*(' + $entry + ')?\s*\}\s*\}\s*$')) {
        throw 'Invalid offload.json. Expected a projects object with an optional ODVGateway.Tests string.'
    }
    $projects = (ConvertFrom-Json -InputObject $json).projects
    if (-not $projects.PSObject.Properties['ODVGateway.Tests']) { return $null }
    $filter = $projects.'ODVGateway.Tests'
    if ($filter.Length -gt 0 -and [string]::IsNullOrWhiteSpace($filter)) {
        throw 'Invalid offload.json. A nonempty filter cannot be whitespace.'
    }

    # Telemetry reads only top-level TRX files. Preserve the adapter's originals.
    $remote = @(Get-ChildItem -LiteralPath (Join-Path $ResultsDirectory 'offload') -Recurse -File -Filter '*.trx')
    if ($remote.Count -ne 1 -or $remote[0].BaseName -ne 'ODVGateway.Tests') {
        throw 'Expected one remote ODVGateway.Tests TRX.'
    }
    Copy-Item -LiteralPath $remote[0].FullName -Destination (Join-Path $ResultsDirectory 'remote-unit.trx')
    return $filter
}

function Add-UnitResult([string]$Name, [Collections.Generic.HashSet[string]]$Passed) {
    $trx = New-Object System.Xml.XmlDocument
    $trx.Load((Join-Path $ResultsDirectory $Name))
    $counts = $trx.TestRun.ResultSummary.Counters
    if ([int]$counts.executed -le 0 -or [int]$counts.total -lt [int]$counts.executed) {
        throw "Invalid or zero execution count in $Name."
    }
    foreach ($row in $trx.TestRun.Results.UnitTestResult) {
        if ($row.outcome -ceq 'Passed') { [void]$Passed.Add($row.testName) }
    }
}

function Assert-UnitInventory([Collections.Generic.HashSet[string]]$Passed) {
    # VSTest lists xUnit display names, including the arguments of each theory row.
    # Read every line after the heading so a new namespace cannot escape the check.
    $language = $env:DOTNET_CLI_UI_LANGUAGE
    try {
        $env:DOTNET_CLI_UI_LANGUAGE = 'en-US'
        $listing = @(& dotnet test $Project --configuration $Configuration --list-tests)
        if ($LASTEXITCODE -ne 0) { throw "Unit test discovery exited with code $LASTEXITCODE." }
    }
    finally { $env:DOTNET_CLI_UI_LANGUAGE = $language }
    $heading = [Array]::IndexOf($listing, 'The following Tests are available:')
    if ($heading -lt 0) { throw 'Missing VSTest inventory heading.' }
    $inventory = @($listing | Select-Object -Skip ($heading + 1) | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if (!$inventory.Count) { throw 'Empty unit test inventory.' }
    $missing = @($inventory | Where-Object { !$Passed.Contains($_) })
    if ($missing.Count) { throw "Missing passing unit test results: $($missing -join ', ')" }
    Write-Host "Verified $($inventory.Count) locally discovered unit tests."
}

$remainder = Get-UnitRemainder
$passed = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
if ($null -ne $remainder) {
    Add-UnitResult 'remote-unit.trx' $passed
    if ($remainder.Length -eq 0) {
        Assert-UnitInventory $passed
        return
    }
}
$arguments = @('test', $Project, '--configuration', $Configuration,
    '--logger', 'trx;LogFileName=local-ci-unit.trx', '--results-directory', $ResultsDirectory)
if ($remainder) { $arguments += @('--filter', $remainder) }
Write-Host "Running: dotnet $($arguments -join ' ')"
& dotnet @arguments
if ($LASTEXITCODE -ne 0) { throw "dotnet test exited with code $LASTEXITCODE" }
if ($remainder) {
    Add-UnitResult 'local-ci-unit.trx' $passed
    Assert-UnitInventory $passed
}
