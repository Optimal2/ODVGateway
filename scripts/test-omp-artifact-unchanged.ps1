#requires -Version 7.0
<#
.SYNOPSIS
    Proves the ODVGateway OMP artifact bytes are unchanged across a campaign.

.DESCRIPTION
    Builds the OMP web-app artifact (componentKey 'odvgateway-web') from two
    git worktrees - one pinned to the campaign base commit, one at the current
    HEAD - and compares the registered content hash (the canonical directory
    hash of the extracted payload tree) and the payload entries between the
    two builds. Both worktrees are created under a scratch folder outside the
    repository and removed afterwards; the operator checkout is never written.

    The script also greps build-omp-objects.ps1 and every helper under
    scripts/omp/ for any reference to sign-artifacts.ps1,
    sign-standalone-payload.ps1, signtool, Authenticode
    (Get-/Set-AuthenticodeSignature), the external signing helper, Trusted
    Signing, or a generic signing call, so the OMP artifact path is proved
    to be free of signing calls.

    Exit codes: 0 = passed; 1 = hash mismatch; 2 = payload entries mismatch; 3
    = signing reference found in the OMP artifact path; 4 = build or worktree
    error.

.PARAMETER BaseCommit
    Git ref or commit to use as the baseline. Default origin/main.

.PARAMETER HeadCommit
    Git ref or commit to use as the comparison. Default HEAD.

.PARAMETER OmpRepositoryRoot
    Path to the OpenModulePlatform checkout that holds scripts/deployment/
    new-omp-artifact-package.ps1. An explicit value wins; otherwise
    $env:OMP_PLATFORM_ROOT, then the sibling OpenModulePlatform folder.

.PARAMETER ScratchRoot
    Parent for the two comparison worktrees and build output. Defaults to
    ODVGateway-omp-unchanged-test under AO_JOB_SCRATCH when set, otherwise
    under the repository's git-ignored artifacts/ directory. The script
    removes both worktrees and the parent scratch directory it created.

.PARAMETER KeepWorktrees
    Skip worktree removal for debugging. The script still prints the worktree
    paths so the operator can clean them up.

.EXAMPLE
    pwsh -NoProfile -NonInteractive -File scripts/test-omp-artifact-unchanged.ps1

.EXAMPLE
    pwsh -NoProfile -NonInteractive -File scripts/test-omp-artifact-unchanged.ps1 -BaseCommit 2e39688
#>
[CmdletBinding()]
param(
    [string]$BaseCommit = 'origin/main',
    [string]$HeadCommit = 'HEAD',
    [string]$OmpRepositoryRoot = '',
    [string]$ScratchRoot = '',
    [switch]$KeepWorktrees
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-GitRef {
    param([string]$Ref)

    if ([string]::IsNullOrWhiteSpace($Ref)) {
        throw 'A git ref was empty.'
    }
    if ($Ref -notmatch '^[A-Za-z0-9._/@{}~^-]+$') {
        throw "Git ref '$Ref' is invalid: only letters, digits and . _ / @ { } ~ ^ - are accepted, with no whitespace."
    }
}

Assert-GitRef -Ref $BaseCommit
Assert-GitRef -Ref $HeadCommit

$repositoryRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$repositoryGit = Join-Path $repositoryRoot '.git'
if (-not (Test-Path -LiteralPath $repositoryGit)) {
    throw "Repository git directory was not found: $repositoryGit"
}

if ([string]::IsNullOrWhiteSpace($OmpRepositoryRoot)) {
    $candidates = @(
        $env:OMP_PLATFORM_ROOT,
        (Join-Path (Split-Path -Parent $repositoryRoot) 'OpenModulePlatform')
    )
    foreach ($candidate in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($candidate) -and
            (Test-Path -LiteralPath (Join-Path $candidate 'scripts\deployment\new-omp-artifact-package.ps1') -PathType Leaf)) {
            $OmpRepositoryRoot = (Resolve-Path -LiteralPath $candidate).Path
            break
        }
    }
}
if ([string]::IsNullOrWhiteSpace($OmpRepositoryRoot) -or
    -not (Test-Path -LiteralPath (Join-Path $OmpRepositoryRoot 'scripts\deployment\new-omp-artifact-package.ps1') -PathType Leaf)) {
    throw 'OpenModulePlatform checkout was not found. Pass -OmpRepositoryRoot or set OMP_PLATFORM_ROOT.'
}

if ([string]::IsNullOrWhiteSpace($ScratchRoot)) {
    if (-not [string]::IsNullOrWhiteSpace($env:AO_JOB_SCRATCH)) {
        $ScratchRoot = Join-Path $env:AO_JOB_SCRATCH 'ODVGateway-omp-unchanged-test'
    }
    else {
        $ScratchRoot = Join-Path $repositoryRoot 'artifacts\omp-unchanged-test'
    }
}
$ScratchRoot = [System.IO.Path]::GetFullPath($ScratchRoot)
New-Item -ItemType Directory -Path $ScratchRoot -Force | Out-Null

$worktreesRoot = Join-Path $ScratchRoot 'worktrees'
$baseWorktree = Join-Path $worktreesRoot ('base-' + [Guid]::NewGuid().ToString('N'))
$headWorktree = Join-Path $worktreesRoot ('head-' + [Guid]::NewGuid().ToString('N'))
$baseOutput = Join-Path $ScratchRoot ('base-build-' + [Guid]::NewGuid().ToString('N'))
$headOutput = Join-Path $ScratchRoot ('head-build-' + [Guid]::NewGuid().ToString('N'))
$baseExtract = Join-Path $ScratchRoot ('base-extract-' + [Guid]::NewGuid().ToString('N'))
$headExtract = Join-Path $ScratchRoot ('head-extract-' + [Guid]::NewGuid().ToString('N'))

$createdWorktrees = @()
$createdOutputDirs = @($baseOutput, $headOutput)
$createdExtractDirs = @($baseExtract, $headExtract)

function Remove-CreatedDirectories {
    if (-not $KeepWorktrees) {
        foreach ($path in @($createdWorktrees)) {
            if (Test-Path -LiteralPath $path) {
                # Unregister the worktree so no prunable entry accumulates in
                # the shared repository metadata; fall back to a plain removal
                # only when git cannot remove it.
                & git -C $repositoryRoot worktree remove --force $path 2>&1 | Out-Null
                if ($LASTEXITCODE -ne 0 -and (Test-Path -LiteralPath $path)) {
                    Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
        foreach ($path in @($createdOutputDirs + $createdExtractDirs)) {
            if (Test-Path -LiteralPath $path) {
                Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        if (Test-Path -LiteralPath $worktreesRoot) {
            Remove-Item -LiteralPath $worktreesRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function New-ComparisonWorktree {
    param(
        [string]$Ref,
        [string]$Destination
    )

    Write-Host "Creating worktree for $Ref"
    & git -C $repositoryRoot worktree add --detach --quiet $Destination $Ref
    if ($LASTEXITCODE -ne 0) {
        throw "git worktree add failed for '$Ref' at $Destination with exit code $LASTEXITCODE."
    }
    return (Resolve-Path -LiteralPath $Destination).Path
}

function Get-ArtifactZip {
    # Returns the OMP artifact package zip for $WorktreePath. The shared OMP
    # builder publishes and packs in one call, so this is a thin wrapper that
    # only reports the produced artifact path. Letting the shared helper own
    # the dotnet publish / PathMap wiring sidesteps a known PowerShell+MSBuild
    # quirk where -p:PathMap=A,B fails to bind when B contains a colon.
    param(
        [string]$WorktreePath,
        [string]$OutputRoot
    )

    $ompOutput = Join-Path $OutputRoot 'omp-build'
    if (Test-Path -LiteralPath $ompOutput) {
        Remove-Item -LiteralPath $ompOutput -Recurse -Force
    }

    & (Join-Path $OmpRepositoryRoot 'scripts\omp\build-repository-objects.ps1') `
        -RepositoryRoot $WorktreePath `
        -OmpRepositoryRoot $OmpRepositoryRoot `
        -OutputRoot $ompOutput `
        -ComponentKey 'odvgateway-web' `
        -BuildArtifacts `
        -Configuration Release | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "OMP artifact build failed for $WorktreePath with exit code $LASTEXITCODE."
    }

    $manifestPath = Join-Path $WorktreePath 'omp-components.json'
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    $component = @($manifest.components | Where-Object { $_.componentKey -eq 'odvgateway-web' })[0]
    if ($null -eq $component) {
        throw "Component 'odvgateway-web' was not found in $manifestPath."
    }
    $packageName = '{0}__{1}__{2}__{3}__{4}.zip' -f `
        [string]$component.moduleKey,
        [string]$component.appKey,
        [string]$component.packageType,
        [string]$component.targetName,
        [string]$component.version

    $artifactZip = Join-Path $ompOutput (Join-Path 'artifacts' $packageName)
    if (-not (Test-Path -LiteralPath $artifactZip -PathType Leaf)) {
        throw "OMP artifact package was not found: $artifactZip"
    }
    return (Resolve-Path -LiteralPath $artifactZip).Path
}

function Extract-Payload {
    param(
        [string]$ArtifactZip,
        [string]$Destination
    )

    if (Test-Path -LiteralPath $Destination) {
        Remove-Item -LiteralPath $Destination -Recurse -Force
    }
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    Expand-Archive -LiteralPath $ArtifactZip -DestinationPath $Destination -Force
    $payloadZip = Join-Path $Destination 'payload\artifact.zip'
    if (-not (Test-Path -LiteralPath $payloadZip -PathType Leaf)) {
        throw "Extracted payload zip was not found: $payloadZip"
    }
    $payloadRoot = Join-Path $Destination 'payload-tree'
    if (Test-Path -LiteralPath $payloadRoot) {
        Remove-Item -LiteralPath $payloadRoot -Recurse -Force
    }
    New-Item -ItemType Directory -Path $payloadRoot -Force | Out-Null
    Expand-Archive -LiteralPath $payloadZip -DestinationPath $payloadRoot -Force
    return $payloadRoot
}

function Get-CanonicalDirectoryHash {
    param([string]$DirectoryPath)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $root = (Get-Item -LiteralPath $DirectoryPath).FullName
        $files = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force |
            ForEach-Object {
                $relative = [System.IO.Path]::GetRelativePath($root, $_.FullName).Replace('\', '/')
                [pscustomobject]@{
                    RelativePath = $relative
                    FullName     = $_.FullName
                }
            } |
            Sort-Object -Property RelativePath)

        foreach ($file in $files) {
            $relativeBytes = [System.Text.Encoding]::UTF8.GetBytes($file.RelativePath)
            $null = $sha.TransformBlock($relativeBytes, 0, $relativeBytes.Length, $null, 0)
            $zero = New-Object 'byte[]' 1
            $null = $sha.TransformBlock($zero, 0, 1, $null, 0)
            $content = [System.IO.File]::ReadAllBytes($file.FullName)
            $null = $sha.TransformBlock($content, 0, $content.Length, $null, 0)
        }
        $null = $sha.TransformFinalBlock((New-Object 'byte[]' 0), 0, 0)
        # PowerShell 5.1 BitConverter returns decimal pairs; ToString('X2') per
        # byte produces the canonical lowercase SHA-256 hex string the
        # directory hash is compared as. Assign each AppendFormat return to
        # $null so its StringBuilder output does not leak into the function's
        # success stream and contaminate the hash string.
        $hexBuilder = New-Object 'System.Text.StringBuilder' (2 * $sha.Hash.Length)
        foreach ($byte in $sha.Hash) {
            $null = $hexBuilder.AppendFormat('{0:x2}', $byte)
        }
        return $hexBuilder.ToString()
    }
    finally {
        $sha.Dispose()
    }
}

function Get-PayloadEntries {
    param([string]$PayloadRoot)

    $map = @{}
    $root = (Get-Item -LiteralPath $PayloadRoot).FullName
    foreach ($file in @(Get-ChildItem -LiteralPath $root -Recurse -File -Force)) {
        $relative = [System.IO.Path]::GetRelativePath($root, $file.FullName).Replace('\', '/')
        $map[$relative] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
    }
    return $map
}

function Compare-PayloadEntries {
    param(
        [hashtable]$BaseEntries,
        [hashtable]$HeadEntries
    )

    $missing = @($BaseEntries.Keys | Where-Object { -not $HeadEntries.ContainsKey($_) } | Sort-Object)
    $extra = @($HeadEntries.Keys | Where-Object { -not $BaseEntries.ContainsKey($_) } | Sort-Object)
    $mismatching = @($BaseEntries.Keys | Where-Object {
        $HeadEntries.ContainsKey($_) -and $BaseEntries[$_] -ne $HeadEntries[$_]
    } | Sort-Object)
    return [pscustomobject]@{
        Missing       = $missing
        Extra         = $extra
        Mismatching   = $mismatching
        MissingCount  = $missing.Count
        ExtraCount    = $extra.Count
        MismatchingCount = $mismatching.Count
        Passed        = ($missing.Count -eq 0 -and $extra.Count -eq 0 -and $mismatching.Count -eq 0)
    }
}

function Test-OmpSigningReachable {
    param([string]$RepositoryPath)

    $patternGroups = @(
        @{ Name = 'sign-artifacts.ps1'; Regex = 'sign-artifacts\.ps1' },
        @{ Name = 'sign-standalone-payload.ps1'; Regex = 'sign-standalone-payload\.ps1' },
        @{ Name = 'signtool'; Regex = '(?i)signtool' },
        @{ Name = 'Authenticode';       Regex = 'Authenticode' },
        @{ Name = 'Get-AuthenticodeSignature'; Regex = 'Get-AuthenticodeSignature' },
        @{ Name = 'Set-AuthenticodeSignature'; Regex = 'Set-AuthenticodeSignature' },
        @{ Name = 'signing helper reference'; Regex = '(?i)\bsigning[- ]helper\b' },
        @{ Name = 'Trusted Signing'; Regex = 'Trusted Signing' },
        @{ Name = 'generic signing call'; Regex = '(?i)\bsign(ing)?\b' }
    )

    $targets = @(
        (Join-Path $RepositoryPath 'build-omp-objects.ps1')
        (Join-Path $RepositoryPath 'scripts/omp')
    )

    $findings = @()
    foreach ($target in $targets) {
        if (-not (Test-Path -LiteralPath $target)) {
            continue
        }
        $isDirectory = (Get-Item -LiteralPath $target) -is [System.IO.DirectoryInfo]
        if ($isDirectory) {
            $files = @(Get-ChildItem -LiteralPath $target -Recurse -File -Filter '*.ps1')
        }
        else {
            $files = @(Get-Item -LiteralPath $target)
        }
        foreach ($file in $files) {
            $content = Get-Content -LiteralPath $file.FullName -Raw -ErrorAction SilentlyContinue
            if ($null -eq $content) {
                continue
            }
            foreach ($group in $patternGroups) {
                $match = [regex]::Match($content, $group.Regex)
                if ($match.Success) {
                    $findings += [pscustomobject]@{
                        Path     = $file.FullName.Substring($RepositoryPath.Length).TrimStart('\', '/')
                        Pattern  = $group.Name
                        Snippet  = $match.Value
                    }
                }
            }
        }
    }
    return $findings
}

try {
    Write-Host "Repository: $repositoryRoot"
    Write-Host "Base ref:   $BaseCommit"
    Write-Host "Head ref:   $HeadCommit"
    Write-Host "OMP root:   $OmpRepositoryRoot"
    $ompCommitLines = @(& git -C $OmpRepositoryRoot rev-parse HEAD 2>&1)
    $ompCommitSha = if ($ompCommitLines.Count -gt 0) { "$($ompCommitLines[0])".Trim() } else { '' }
    if ($LASTEXITCODE -eq 0) {
        Write-Host "OMP commit:   $ompCommitSha"
    }
    else {
        Write-Host "OMP commit:   (could not resolve: $ompCommitSha)"
    }
    Write-Host "Scratch:    $ScratchRoot"

    $baseWorktreePath = New-ComparisonWorktree -Ref $BaseCommit -Destination $baseWorktree
    $headWorktreePath = New-ComparisonWorktree -Ref $HeadCommit -Destination $headWorktree
    $createdWorktrees += $baseWorktreePath
    $createdWorktrees += $headWorktreePath

    $baseArtifactZip = Get-ArtifactZip -WorktreePath $baseWorktreePath -OutputRoot $baseOutput
    $headArtifactZip = Get-ArtifactZip -WorktreePath $headWorktreePath -OutputRoot $headOutput
    Write-Host "Base artifact:    $baseArtifactZip"
    Write-Host "Head artifact:    $headArtifactZip"

    $basePayload = Extract-Payload -ArtifactZip $baseArtifactZip -Destination $baseExtract
    $headPayload = Extract-Payload -ArtifactZip $headArtifactZip -Destination $headExtract

    $baseHash = Get-CanonicalDirectoryHash -DirectoryPath $basePayload
    $headHash = Get-CanonicalDirectoryHash -DirectoryPath $headPayload
    Write-Host ''
    Write-Host "Base registered content hash: $baseHash"
    Write-Host "Head registered content hash: $headHash"

    $baseEntries = Get-PayloadEntries -PayloadRoot $basePayload
    $headEntries = Get-PayloadEntries -PayloadRoot $headPayload
    $entryComparison = Compare-PayloadEntries -BaseEntries $baseEntries -HeadEntries $headEntries
    Write-Host ''
    Write-Host "Base payload entries: $($baseEntries.Count)"
    Write-Host "Head payload entries: $($headEntries.Count)"
    Write-Host "Missing:   $($entryComparison.MissingCount)"
    Write-Host "Extra:     $($entryComparison.ExtraCount)"
    Write-Host "Mismatch:  $($entryComparison.MismatchingCount)"

    $signingFindings = @(Test-OmpSigningReachable -RepositoryPath $repositoryRoot)
    Write-Host ''
    if ($signingFindings.Count -gt 0) {
        Write-Host "FAIL: signing reference(s) reachable from the OMP artifact path:"
        foreach ($finding in $signingFindings) {
            Write-Host "  $($finding.Path): $($finding.Pattern) ($($finding.Snippet))"
        }
    }
    else {
        Write-Host "PASS: no signing call reachable from build-omp-objects.ps1 or scripts/omp/."
    }

    $hashPassed = ($baseHash -eq $headHash)
    $entriesPassed = $entryComparison.Passed
    $signingPassed = ($signingFindings.Count -eq 0)

    Write-Host ''
    Write-Host "OMP artifact unchanged test summary:"
    Write-Host "  registered content hash identical: $hashPassed"
    Write-Host "  payload entries identical:         $entriesPassed"
    Write-Host "  no signing reference reachable:    $signingPassed"

    if (-not $signingPassed) { exit 3 }
    if (-not $hashPassed)     { exit 1 }
    if (-not $entriesPassed)  { exit 2 }
    exit 0
}
finally {
    Remove-CreatedDirectories
}
