#requires -Version 5.1
<#
.SYNOPSIS
    Signs the first-party binaries of an ODVGateway standalone payload directory.

.DESCRIPTION
    Signs the payload files that belong to this repository -- the .dll/.exe
    files whose base name equals the AssemblyName (or the project file name
    when no AssemblyName is set) of a project under src/ in this repository
    (today ODVGateway.dll and the ODVGateway.exe apphost), found at the
    payload root where dotnet publish puts the application's own assemblies.
    Subdirectories are never signed, so a planted copy such as
    sub/ODVGateway.dll is left untouched. The names are derived from the
    .csproj files, never hard-coded, and no other file (third-party
    assemblies, runtime files, json, config) is ever passed to the signing
    helper.

    Signing itself is delegated to the external helper
    scripts/deployment/sign-artifacts.ps1 in the sibling OpenModulePlatform
    clone, exactly like the OpenDocViewer standalone installer build script
    does: each first-party file is signed in place by path
    (-Path <file> -IncludePattern <file name> -SkipIfUnconfigured), and the
    resulting Get-AuthenticodeSignature status must be Valid. When signing is
    not configured (missing helper, or the helper's "Trusted Signing is not
    configured" message) the script warns and exits 0 with nothing changed,
    or exits 3 when -RequireSignature is used.

    The script refuses a -PayloadDirectory inside the repository's src/,
    publish/ or payload/ folders, inside the real OMP artifact output
    folders (artifacts/omp-objects/, the default -OutputRoot of
    scripts/omp/build-repository-objects.ps1, and artifacts/archive/, its
    legacy package lookup), or exactly at the artifacts/ root, so it can
    never reach the OMP artifact path. Other folders under artifacts/
    (notably artifacts/standalone-installer*, where the standalone build
    extracts its payload) are allowed.

    Exit codes: 0 = first-party binaries signed, or signing not configured
    (warning, nothing changed, manifest entries "not-configured"); 3 =
    signing not configured and -RequireSignature was used; any other
    non-zero code = failure.

.PARAMETER PayloadDirectory
    Directory holding the standalone payload (for example an expanded
    ODVGateway-<tag>.zip). First-party binaries are taken from the payload root only.

.PARAMETER SignScript
    Path to the external signing helper. Defaults to the sibling
    OpenModulePlatform clone's scripts/deployment/sign-artifacts.ps1,
    resolved relative to this repository's root.

.PARAMETER RequireSignature
    Turns "signing not configured" from a warning into an error. A file that
    was passed to the helper but whose signature is not Valid is always an
    error, with or without this switch.

.PARAMETER SignedListPath
    Optional path of a JSON report written on success. It is an array with
    one {"relativePath","sha256Before","sha256After","status"} object per
    first-party file; status is "signed" or "not-configured". Paths use
    forward slashes and are relative to the payload directory.

.EXAMPLE
    pwsh -NoProfile -NonInteractive -File scripts/sign-standalone-payload.ps1 -PayloadDirectory .\expanded-zip -SignedListPath .\signed.json

.EXAMPLE
    pwsh -NoProfile -NonInteractive -File scripts/sign-standalone-payload.ps1 -PayloadDirectory .\expanded-zip -RequireSignature
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$PayloadDirectory,

    [Parameter()]
    [string]$SignScript = '',

    [Parameter()]
    [switch]$RequireSignature,

    [Parameter()]
    [string]$SignedListPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-FirstPartyBinaryBaseNames {
    # Derives the first-party binary base names from the .csproj files under
    # the repository's src/ directory: the AssemblyName when one is set, the
    # project file name otherwise. Returns lowercase-invariant distinct names.
    param(
        [Parameter(Mandatory = $true)]
        [string]$SrcRoot
    )

    if (-not (Test-Path -LiteralPath $SrcRoot -PathType Container)) {
        throw "Source directory was not found: $SrcRoot"
    }

    $names = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $projects = @(Get-ChildItem -LiteralPath $SrcRoot -Recurse -Filter '*.csproj' -File)
    foreach ($project in $projects) {
        [xml]$projectXml = Get-Content -LiteralPath $project.FullName -Raw
        $assemblyName = ''
        $node = $projectXml.SelectSingleNode('//AssemblyName')
        if ($null -ne $node -and -not [string]::IsNullOrWhiteSpace($node.InnerText)) {
            $assemblyName = $node.InnerText.Trim()
        }
        else {
            $assemblyName = [System.IO.Path]::GetFileNameWithoutExtension($project.Name)
        }
        $names.Add($assemblyName) | Out-Null
    }

    return @($names)
}

function Assert-PayloadDirectoryAllowed {
    # Refuses a payload directory inside the repository's src/, publish/ or
    # payload/ folders, inside the real OMP artifact output folders
    # (artifacts/omp-objects/ and artifacts/archive/), or exactly at the
    # artifacts/ root, so payload signing can never reach the OMP artifact
    # path. Other folders under artifacts/ (notably
    # artifacts/standalone-installer*, where the standalone build extracts
    # its payload) are allowed. Returns the resolved payload directory.
    # Throws otherwise, including when the directory does not exist.
    param(
        [Parameter(Mandatory = $true)]
        [string]$CandidateDirectory,

        [Parameter(Mandatory = $true)]
        [string]$RepositoryRoot
    )

    if (-not (Test-Path -LiteralPath $CandidateDirectory -PathType Container)) {
        throw "Payload directory was not found: $CandidateDirectory"
    }
    $resolvedPayload = (Resolve-Path -LiteralPath $CandidateDirectory).Path.TrimEnd('\', '/')
    $resolvedRoot = [System.IO.Path]::GetFullPath($RepositoryRoot).TrimEnd('\', '/')

    $refusedSubtrees = @(
        (Join-Path $resolvedRoot 'src'),
        (Join-Path $resolvedRoot 'publish'),
        (Join-Path $resolvedRoot 'payload'),
        (Join-Path $resolvedRoot 'artifacts/omp-objects'),
        (Join-Path $resolvedRoot 'artifacts/archive')
    )
    foreach ($refused in $refusedSubtrees) {
        $refusedFull = [System.IO.Path]::GetFullPath($refused).TrimEnd('\', '/')
        if ($resolvedPayload.Equals($refusedFull, [System.StringComparison]::OrdinalIgnoreCase) -or
            $resolvedPayload.StartsWith($refusedFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Payload directory '$resolvedPayload' is inside the refused repository folder '$refusedFull' (src/, publish/, payload/ and OMP artifact output folders are never signed)."
        }
    }

    $artifactsRoot = [System.IO.Path]::GetFullPath((Join-Path $resolvedRoot 'artifacts')).TrimEnd('\', '/')
    if ($resolvedPayload.Equals($artifactsRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Payload directory '$resolvedPayload' is the refused repository artifacts/ root, which holds OMP artifact output. Point -PayloadDirectory at an extracted payload instead."
    }

    return $resolvedPayload
}

function Get-PayloadRelativePath {
    param(
        [Parameter(Mandatory = $true)][string]$PayloadRoot,
        [Parameter(Mandatory = $true)][string]$FullPath
    )

    $root = $PayloadRoot.TrimEnd('\', '/') + '\'
    if (-not $FullPath.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "File '$FullPath' is not inside the payload directory '$PayloadRoot'."
    }
    return $FullPath.Substring($root.Length).Replace('\', '/')
}

function Invoke-PayloadSignScript {
    # Signs one file through the external helper in an isolated runspace, so
    # the helper's exit codes cannot end this script (the same isolation the
    # OpenDocViewer standalone installer build script uses). Returns the
    # helper's "not configured" message when signing was skipped, or an empty
    # string when the helper ran. Throws when the helper itself failed.
    param(
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string]$IncludePattern
    )

    $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $runspace.Open()
    $powerShell = [System.Management.Automation.PowerShell]::Create()
    try {
        $powerShell.Runspace = $runspace
        $runspace.SessionStateProxy.SetVariable('SignScript', $ScriptPath)
        $runspace.SessionStateProxy.SetVariable('SignFilePath', $FilePath)
        $runspace.SessionStateProxy.SetVariable('SignIncludePattern', $IncludePattern)
        $powerShell.AddScript({
            $LASTEXITCODE = 0
            & $SignScript -Path $SignFilePath -IncludePattern $SignIncludePattern -SkipIfUnconfigured
            if ($LASTEXITCODE -ne 0) {
                throw "External signing helper exited with code $LASTEXITCODE."
            }
        }.ToString()) | Out-Null
        try {
            $output = $powerShell.Invoke()
        }
        catch {
            throw "Signing script failed: $($_.Exception.Message)"
        }
        foreach ($item in $output) {
            Write-Host ([string]$item)
        }
        foreach ($warning in $powerShell.Streams.Warning) {
            Write-Warning $warning.Message
        }
        $skipReason = ''
        foreach ($information in $powerShell.Streams.Information) {
            $message = $information.ToString()
            Write-Host $message
            # The helper signals unresolved configuration via Write-Host and exit 0.
            if ($message -match '^Trusted Signing is not configured\b') {
                $skipReason = $message
            }
        }
        if ($powerShell.HadErrors) {
            $details = @($powerShell.Streams.Error | ForEach-Object { $_.ToString() }) -join '; '
            throw "Signing script failed: $details"
        }
        return $skipReason
    }
    finally {
        $powerShell.Dispose()
        $runspace.Dispose()
    }
}

$repositoryRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$resolvedPayload = Assert-PayloadDirectoryAllowed -CandidateDirectory $PayloadDirectory -RepositoryRoot $repositoryRoot

if ([string]::IsNullOrWhiteSpace($SignScript)) {
    $SignScript = Join-Path $repositoryRoot '..\OpenModulePlatform\scripts\deployment\sign-artifacts.ps1'
}
$SignScript = [System.IO.Path]::GetFullPath($SignScript)

$firstPartyNames = @(Get-FirstPartyBinaryBaseNames -SrcRoot (Join-Path $repositoryRoot 'src'))
if ($firstPartyNames.Count -eq 0) {
    throw "No .csproj projects were found under '$repositoryRoot\src'; cannot determine the first-party binaries."
}
$firstPartySet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($name in $firstPartyNames) {
    $firstPartySet.Add($name) | Out-Null
}
Write-Host "First-party binary base names: $($firstPartyNames -join ', ')"

$candidates = @(Get-ChildItem -LiteralPath $resolvedPayload -File | Where-Object {
    ($_.Extension -eq '.dll' -or $_.Extension -eq '.exe') -and
    $firstPartySet.Contains([System.IO.Path]::GetFileNameWithoutExtension($_.Name))
} | Sort-Object FullName)
if ($candidates.Count -eq 0) {
    throw "No first-party binary ($($firstPartyNames -join ', ') with extension .dll or .exe) was found under '$resolvedPayload'."
}
Write-Host "First-party files: $($candidates.Count)"

$entries = @()
$skipReason = ''
$helperMissing = -not (Test-Path -LiteralPath $SignScript -PathType Leaf)
if ($helperMissing) {
    $skipReason = "Signing script was not found at '$SignScript'."
}
else {
    foreach ($candidate in $candidates) {
        if (-not [string]::IsNullOrEmpty($skipReason)) {
            break
        }
        $before = (Get-FileHash -LiteralPath $candidate.FullName -Algorithm SHA256).Hash
        $reason = Invoke-PayloadSignScript -ScriptPath $SignScript -FilePath $candidate.FullName -IncludePattern $candidate.Name
        $after = (Get-FileHash -LiteralPath $candidate.FullName -Algorithm SHA256).Hash
        if (-not [string]::IsNullOrEmpty($reason)) {
            $skipReason = $reason
            break
        }
        $signature = Get-AuthenticodeSignature -LiteralPath $candidate.FullName
        if ($signature.Status -ne 'Valid') {
            throw "Signing failed: the signature status of '$($candidate.FullName)' is '$($signature.Status)' after signing."
        }
        $entries += [pscustomobject]@{
            relativePath = Get-PayloadRelativePath -PayloadRoot $resolvedPayload -FullPath $candidate.FullName
            sha256Before = $before
            sha256After  = $after
            status       = 'signed'
        }
    }
}

if (-not [string]::IsNullOrEmpty($skipReason)) {
    $message = "Signing not configured: $skipReason"
    if ($RequireSignature) {
        Write-Host $message
        exit 3
    }
    Write-Warning "$message Files left unsigned."
    $entries = @()
    foreach ($candidate in $candidates) {
        $hash = (Get-FileHash -LiteralPath $candidate.FullName -Algorithm SHA256).Hash
        $entries += [pscustomobject]@{
            relativePath = Get-PayloadRelativePath -PayloadRoot $resolvedPayload -FullPath $candidate.FullName
            sha256Before = $hash
            sha256After  = $hash
            status       = 'not-configured'
        }
    }
}

if (-not [string]::IsNullOrWhiteSpace($SignedListPath)) {
    $listParent = Split-Path -Parent $SignedListPath
    if (-not [string]::IsNullOrWhiteSpace($listParent) -and -not (Test-Path -LiteralPath $listParent -PathType Container)) {
        New-Item -ItemType Directory -Path $listParent -Force | Out-Null
    }
    $json = ConvertTo-Json -InputObject @($entries) -Depth 8
    # ConvertTo-Json -InputObject @() renders "$null" on Windows PowerShell
    # 5.1; an empty file list must still be a JSON array.
    if ($entries.Count -eq 0) {
        $json = '[]'
    }
    $json | Set-Content -LiteralPath $SignedListPath -Encoding UTF8
    Write-Host "Signed list: $SignedListPath"
}

exit 0
