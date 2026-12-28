#Requires -Version 5.1
<#
.SYNOPSIS
    Runs the OMP Pester script test suites (tests/*.Tests.ps1) and returns a
    pass/fail exit code for use as a blocking gate.

.DESCRIPTION
    Canonical entry point for the script test suites, used by both the local
    pre-push gate (.githooks/pre-push.ps1) and GitHub CI
    (.github/workflows/ci.yml).

    The suites use the Pester 6 dialect ('Should -Be' etc., unchanged from
    Pester 5); the Pester 3.4.0 legacy dialect ('Should Be') was removed in
    Pester 5, and the suites were migrated off it in 2026-09. Pester 3.4.0
    ships inbox with Windows PowerShell 5.1 but is EOL, so the module is
    pinned to an explicit 6.x version instead of floating to whatever a
    machine happens to carry. Callers may invoke this runner with powershell.exe
    or pwsh: every spawned child process runs under the SAME engine
    executable as the parent process (measured 2026-12-19: hard-coded
    powershell.exe children broke suites that need PowerShell 7). One suite
    spawns its own child
    powershell.exe processes as a Windows requirement -- it is the Pester
    MODULE version that is pinned, not the engine requirement. Pester 6.1.0
    ships a net462 binary and runs on Windows PowerShell 5.1 (verified
    2026-09-29: all suites green on both powershell.exe 5.1 and pwsh).

    Shared per-suite harness code lives in tests/*.TestHelpers.ps1 and is
    dot-sourced from each Describe block's BeforeAll, because Pester 6 runs
    every container in a separate session state where file-scope functions
    and variables are not visible.

    Invoke-Pester never sets $LASTEXITCODE, so the explicit exits below ARE
    the contract, and every gate prints a line starting with 'GATE FAIL:'.
    FailedCount alone is not enough: it only counts tests that RAN and
    failed. The runner is the canonical Pester step for every OMP-compatible
    repository (copied verbatim together with pester-bootstrap.ps1 and held
    identical by Check 15, validate-shared-scripts.ps1), so it carries every
    guard the fleet's copies had between them:

      1. Exactly Pester 6.1.0, imported by full path from the
         repository-local cache and verified by ModuleBase and by the loaded
         Pester.dll version -- never "the first Pester that loaded".
      2. A Pester.dll of another version already loaded in the process is
         refused up front with an instruction to start a new process; a
         loaded .NET assembly cannot be unloaded.
      3. The suite inventory is recursive, like Pester's own discovery: a
         *.Tests.ps1 in a subdirectory runs and is counted. It holds only
         files that belong to the repository: inside a git work tree, what
         git ls-files lists (tracked, plus untracked files that are not
         ignored); outside one, a walk of the directory. Either way bin/,
         obj/ and node_modules/ are skipped -- a .NET test project writes
         generated scripts such as playwright.ps1 into bin/ -- and hidden
         files are included. Pester is handed exactly the inventoried suites.
      4. Every *.ps1 in the inventory must be a suite (*.Tests.ps1) or a
         helper (*.TestHelpers.ps1). Anything else -- typically a suite
         renamed away from the glob, such as Foo.Test.ps1 -- fails the run
         instead of silently no longer running.
      5. The containers that ran must be exactly the suite files found (by
         path, not just by count).
      6. Every container must run at least one test: an emptied Describe or a
         suite whose tests were removed is reported as NotRun and would
         otherwise pass next to green suites.
      7. The overall result must be 'Passed' (covers discovery and container
         failures), at least one test must pass, and FailedCount must be 0.
      8. Every container must PASS at least one test. A suite whose every
         test is skipped fails the run however green the other suites are,
         unless the suite file carries an explicit exception with a reason
         on a line of its own:
             # omp-pester: allow-all-skipped <reason>
         which turns the failure into a printed warning.

    Parallel mode (-MaxParallel greater than 1) partitions the inventoried
    suites longest-first across that many hidden, non-interactive child
    processes under the same engine as the parent and merges their
    machine-readable results back in the parent, which applies every guard
    above over the COMBINED result. Each child also gets a per-child
    wall-clock limit (-ChildTimeoutSeconds, default 1800 s, about 2.6x the
    slowest measured child): a child that is still running when its own
    limit expires is killed together with its whole process tree
    (taskkill /T /F, hidden; Windows PowerShell 5.1 has no
    Process.Kill($true)) and fails the gate, naming its assigned suites
    and printing the log it produced so far. The parent continuously copies
    stdout and stderr to separate unbuffered files, including Pester output.
    The .psmodules restore (Ensure-PinnedPester) happens ONCE in the parent
    before fan-out; children import the pinned module by full path and never
    restore, so no two processes write the cache concurrently. A crashed or
    killed child (non-zero exit, missing or partial result file, or an
    assigned suite that never reported) fails the gate: a missing result is
    never treated as zero failures. When a child fails, the parent prints the
    last 300 lines of that child's captured log into its own output (labelled
    with the child number and its suites), so the reason survives on CI where
    the TEMP log files are gone. The parent prints per-suite seconds and
    the wall-clock total, so later runs give before/after numbers per suite.

.EXAMPLE
    powershell.exe -NoProfile -File scripts/omp/run-script-tests.ps1

.EXAMPLE
    powershell.exe -NoProfile -File scripts/omp/run-script-tests.ps1 -MaxParallel 1
    Runs every suite sequentially in this process (the historical behavior):
    no child process is started. Useful for bisecting a failure to a suite
    without the fan-out, and for machines where process creation is costly.
#>
# Invoke-Pester here is the pinned Pester 6.1.0 imported by full path below,
# not the inbox Pester 3.4.0 the compatibility profile measures; -ExcludePath
# exists in 6.1.0.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '',
    Justification = 'Invoke-Pester comes from the pinned Pester 6.1.0 module, not the inbox 3.4.0 profile.')]
[CmdletBinding()]
param(
    # Test-suite directory; defaults to the repository's tests folder. Exists
    # so the zero-execution gate itself can be exercised against a directory
    # whose suites discover no tests (tests/PesterBootstrap.Tests.ps1)
    # without touching the real suites.
    [Parameter(Mandatory = $false)]
    [string] $TestsPath = '',

    # Maximum number of hidden child processes the suites are
    # partitioned across. 1 runs every suite sequentially in this process (the
    # historical behavior, no child process). Higher values split the suites
    # longest-first so the heavy suites do not land in the same child.
    # Children run under the same engine executable as this process. Default 3.

    [Parameter(Mandatory = $false)]
    [int] $MaxParallel = 3,

    # Maximum wall-clock seconds one hidden parallel child may run before
    # the parent kills its whole process tree and fails the gate. The
    # default (1800 s, 30 minutes) is about 2.6x the slowest measured child
    # estimate (682 s for Universal-Package-Provenance, whose time varied
    # 2.6x with machine load: 164 s sequential to 429 s parallel), so even
    # the heaviest suite finishes under load while a truly hung child is
    # still caught in the same run. Measured from each child's own start,
    # in parallel mode only; -MaxParallel 1 runs in-process with no child
    # process to kill, so the limit does not apply there.
    [Parameter(Mandatory = $false)]
    [int] $ChildTimeoutSeconds = 1800,

    # Internal child-mode parameters: the parent fans out by invoking THIS
    # script once per group with -ChildMode and the three file arguments, so
    # no new shared file is needed. Never passed by hand.
    [Parameter(Mandatory = $false, DontShow = $true)]
    [switch] $ChildMode,

    [Parameter(Mandatory = $false, DontShow = $true)]
    [string] $ChildTestsPath = '',

    [Parameter(Mandatory = $false, DontShow = $true)]
    [string] $ChildGroupFile = '',

    [Parameter(Mandatory = $false, DontShow = $true)]
    [string] $ChildResultFile = ''
)

$ErrorActionPreference = 'Stop'

# Pin Pester 6.1.0 explicitly: the suites use the Pester 6 dialect, and
# Windows carries Pester 3.4.0 inbox in the module path, so auto-load could
# silently pick the wrong version and fail every suite with
# CommandNotFoundException ('Should -Be' does not exist in Pester 3.4). The
# pin is satisfied from the repository-local module cache (<repoRoot>/
# .psmodules, gitignored): pester-bootstrap.ps1 restores the exact version
# from PSGallery when the cache is empty and prepends the cache to THIS
# PROCESS's module path only, so neither a missing nor a diverging global
# Pester installation can affect the run.
$script:RequiredPesterVersion = '6.1.0'
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'pester-bootstrap.ps1')

$script:PesterParallelDefaultWeight = 5
# Round 4 A/B ratios set Validate-ComponentVersions=184, PesterParallelRunner=81 and PesterBootstrap=122; other values are the prior three-run medians.
# Unlisted suites (including consumer suites) share the default weight.
$script:PesterParallelSuiteWeights = @{
    'Universal-Package-Provenance.Tests.ps1'  = 350
    'Validate-ComponentVersions.Tests.ps1'    = 184
    'PesterParallelRunner.Tests.ps1'          = 81
    'PesterBootstrap.Tests.ps1'               = 122
    'ModuleSqlGuardBuildIsolation.Tests.ps1'  = 94
    'ModuleSqlGuardBuildRoots.Tests.ps1'      = 71
    'Validate-SharedScripts.Tests.ps1'        = 62
    'LocalCiSharedFilePropagation.Tests.ps1'  = 36
    'ModuleSqlValidatorIdentity.Tests.ps1'    = 28
    'PrePushBranchDeletion.Tests.ps1'         = 28
    'EmbeddedSqlLineEndings.Tests.ps1'        = 25
    'IsolatedBuildRoot.Tests.ps1'             = 23
    'Assert-TestsExecuted.Tests.ps1'          = 18
    'SyncSharedFiles.Tests.ps1'               = 18
    'Get-CiVersionMatrix.Tests.ps1'           = 15
    'List-SharedConsumers.Tests.ps1'          = 15
    'SafeToClean.Tests.ps1'                   = 14
    'ArtifactPackageZipEntryNames.Tests.ps1'  = 13
    'TimeZoneValidatorRegression.Tests.ps1'   = 13
}

function Get-PesterParallelGroups {
    <#
    .SYNOPSIS
        Partitions suite full paths into at most GroupCount groups,
        longest-first (greedy: heaviest suite goes to the currently lightest
        group), deterministically.
    .DESCRIPTION
        Grouping: no two suites share mutable state, so groups are pure
        longest-first partitions with no forced co-location (verified
        2026-12-19 over tests/): environment variables are process-scoped
        -- each child is its own process under the same engine -- and every suite
        that sets one restores it in try/finally or AfterEach; every fixture
        lives under Pester TestDrive or a GUID-suffixed TEMP directory;
        ModuleSqlGuard suites isolate under TEMP/omp-module-sql-guard
        per-caller 64-hex-hash subdirectories; DeploymentDriftWebHealth only
        asserts on loopback URL strings and serves its stub listener on an
        ephemeral free port; no suite writes to the repository tree, opens a
        live SQL connection, or binds a fixed port or fixed shared path. A
        suite that gains shared state must be called out here with a forced
        group instead of joining this partition.
    #>
    param(
        [Parameter(Mandatory = $true)][string[]] $SuitePaths,
        [Parameter(Mandatory = $true)][int] $GroupCount
    )

    $weighted = @()
    foreach ($path in $SuitePaths) {
        $name = [System.IO.Path]::GetFileName($path)
        $weight = $script:PesterParallelDefaultWeight
        if ($script:PesterParallelSuiteWeights.ContainsKey($name)) {
            $weight = $script:PesterParallelSuiteWeights[$name]
        }
        $weighted += [pscustomobject]@{ Path = $path; Name = $name; Weight = $weight }
    }
    # Heaviest first; ties broken by file name then full path, so the same
    # tree always yields the same groups on any machine.
    $ordered = @($weighted | Sort-Object -Property `
        @{ Expression = 'Weight'; Descending = $true }, `
        @{ Expression = 'Name'; Descending = $false }, `
        @{ Expression = 'Path'; Descending = $false })

    $groups = @()
    for ($i = 0; $i -lt $GroupCount; $i++) {
        $groups += [pscustomobject]@{
            Paths = (New-Object System.Collections.Generic.List[string])
            Load  = 0
        }
    }
    foreach ($entry in $ordered) {
        # Strictly-lower wins, so ties stay on the lowest group index.
        $best = 0
        for ($i = 1; $i -lt $groups.Count; $i++) {
            if ($groups[$i].Load -lt $groups[$best].Load) {
                $best = $i
            }
        }
        $groups[$best].Paths.Add($entry.Path)
        $groups[$best].Load += $entry.Weight
    }
    return ,$groups
}

function Invoke-PesterParallelChild {
    <#
    .SYNOPSIS
        Runs one assigned suite group in this process and writes the
        machine-readable result file the parent merges. Exit code 0 means the
        group was measured and the file is complete -- test outcomes are the
        parent's verdict, never this code. Exit code 1 means infrastructure:
        the pin, the group file, the measurement, or the result file itself.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $TestsPath,
        [Parameter(Mandatory = $true)][string] $GroupFile,
        [Parameter(Mandatory = $true)][string] $ResultFile,
        [Parameter(Mandatory = $true)][string] $RequiredVersion
    )

    # Inbox Utility pre-import (Windows PowerShell 5.1 only; best-effort,
    # mirrors scripts/local-ci.ps1): on a machine whose PSModulePath also
    # lists PowerShell 7 module folders, the first use of a Utility function
    # command inside a Pester container resolves the 7.x copy and fails under
    # 5.1. Importing the inbox copy by full path up front keeps this child as
    # robust as the parent. Warn-only: a machine without the inbox copy must
    # still reach the real gate diagnostics.
    if ($PSVersionTable.PSVersion.Major -le 5) {
        try {
            $inboxUtilityManifest = Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1'
            if (Test-Path -LiteralPath $inboxUtilityManifest -PathType Leaf) {
                Import-Module $inboxUtilityManifest -Force -ErrorAction Stop
            }
            $null = Get-Command Get-FileHash -ErrorAction Stop
        }
        catch {
            Write-Warning ("Inbox Utility pre-import failed, continuing without it: " + $_.Exception.Message)
        }
    }

    # Guard 2, like the parent: a foreign Pester.dll cannot be unloaded.
    $conflict = Get-IncompatiblePesterAssembly -RequiredVersion $RequiredVersion
    if ($conflict) {
        Write-Host ('GATE FAIL: ' + (Get-IncompatiblePesterMessage -Conflict $conflict -RequiredVersion $RequiredVersion)) -ForegroundColor Red
        return 1
    }

    # Guard 1, read-only: the parent restored the pin ONCE before fan-out, so
    # this child imports the cache by full path and never restores. A
    # concurrent Save-Module or cache copy from several children would race on
    # the same folder; a missing cache here means the parent's restore is gone
    # and the run cannot be trusted.
    $childCacheRoot = Join-Path $repoRoot '.psmodules'
    $pesterModulePath = Get-PinnedPesterCachePath -CacheRoot $childCacheRoot -RequiredVersion $RequiredVersion
    if (-not $pesterModulePath) {
        Write-Host ("GATE FAIL: parallel child found no Pester $RequiredVersion in the repository-local cache ($childCacheRoot); the parent restores it once before fan-out, so a missing cache is an infrastructure failure, not a skip.") -ForegroundColor Red
        return 1
    }
    Import-Module (Join-Path $pesterModulePath 'Pester.psd1') -Force
    $expectedModuleBase = [System.IO.Path]::GetFullPath($pesterModulePath).TrimEnd('\', '/')
    $loadedPester = Get-Module -Name Pester | Where-Object {
        [System.IO.Path]::GetFullPath($_.ModuleBase).TrimEnd('\', '/') -ieq $expectedModuleBase
    } | Select-Object -First 1
    if (-not $loadedPester -or $loadedPester.Version.ToString() -ne $RequiredVersion) {
        $loadedText = 'nothing'
        if ($loadedPester) {
            $loadedText = $loadedPester.Version.ToString()
        }
        Write-Host "GATE FAIL: parallel child expected Pester $RequiredVersion from $pesterModulePath but loaded '$loadedText'." -ForegroundColor Red
        return 1
    }
    $conflict = Get-IncompatiblePesterAssembly -RequiredVersion $RequiredVersion
    if ($conflict) {
        Write-Host ('GATE FAIL: parallel child importing Pester ' + $RequiredVersion + ': ' + $conflict) -ForegroundColor Red
        return 1
    }
    $assembly = [PesterConfiguration].Assembly
    if (-not $assembly.Location.StartsWith(($expectedModuleBase + '\'), [StringComparison]::OrdinalIgnoreCase)) {
        Write-Host "GATE FAIL: parallel child loaded a foreign Pester.dll from '$($assembly.Location)'." -ForegroundColor Red
        return 1
    }
    $dllVersion = $assembly.GetName().Version.ToString()

    if (-not (Test-Path -LiteralPath $GroupFile -PathType Leaf)) {
        Write-Host "GATE FAIL: parallel child group file not found: $GroupFile." -ForegroundColor Red
        return 1
    }
    # One full suite path per line, written by the parent from its inventory.
    $assigned = @([System.IO.File]::ReadAllText($GroupFile) -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($assigned.Count -eq 0) {
        Write-Host "GATE FAIL: parallel child group file holds no suites: $GroupFile." -ForegroundColor Red
        return 1
    }

    Write-Host ('child started: ' + ($assigned -join ', '))

    # Exactly the assigned suites run. The child rediscovers from the same
    # directory Pester itself would walk (its own walk includes hidden files;
    # a hidden file passed by path is "not found", measured with 6.1.0) and
    # excludes every OTHER *.Tests.ps1 the same way the parent does -- by
    # -like with escaping. Invoke-Pester is handed the directory, never file
    # paths, so hidden suites run exactly like they do sequentially.
    $excludedSuitePaths = @([System.IO.Directory]::GetFiles($TestsPath, '*.ps1', [System.IO.SearchOption]::AllDirectories) |
        Where-Object { $_.EndsWith('.Tests.ps1', [System.StringComparison]::OrdinalIgnoreCase) -and $assigned -notcontains $_ } |
        ForEach-Object { [System.Management.Automation.WildcardPattern]::Escape($_) })

    $runResult = Invoke-Pester -Path $TestsPath -ExcludePath $excludedSuitePaths -PassThru
    # Report actual containers, including any unexpected or duplicate paths.
    # Filtering by assignment here would hide discovery errors from the parent.
    $entries = foreach ($container in $runResult.Containers) {
        $path = [string]$container.Item
        if ($container.Item -is [System.IO.FileSystemInfo]) {
            $path = $container.Item.FullName
        }
        [pscustomobject]@{
            path    = [System.IO.Path]::GetFullPath($path)
            result  = [string]$container.Result
            passed  = $container.PassedCount
            failed  = $container.FailedCount
            skipped = $container.SkippedCount
            notRun  = $container.NotRunCount
            total   = $container.TotalCount
            seconds = [Math]::Round($container.Duration.TotalSeconds, 1)
        }
    }

    $payload = [pscustomobject]@{
        version       = 1
        pesterVersion = $RequiredVersion
        moduleBase    = $expectedModuleBase
        dllVersion    = $dllVersion
        overall       = [string]$runResult.Result
        failedCount   = $runResult.FailedCount
        suites        = @($entries)
    }
    try {
        $json = ConvertTo-Json -InputObject $payload -Depth 4
        [System.IO.File]::WriteAllText($ResultFile, $json, [System.Text.UTF8Encoding]::new($false))
    }
    catch {
        Write-Host ("GATE FAIL: parallel child could not write its result file '$ResultFile': " + $_.Exception.Message) -ForegroundColor Red
        return 1
    }

    foreach ($entry in $entries) {
        $childLine = ('  [child] ' + [System.IO.Path]::GetFileName($entry.path) + ': ' + $entry.seconds + ' s (' + $entry.result + ')')
        Write-Host $childLine
    }
    return 0
}

function Test-PesterAllowAllSkipped {
    <#
    .SYNOPSIS
        Returns the reason from a suite file's '# omp-pester:
        allow-all-skipped <reason>' exception line, or '' when the file
        carries no valid exception. Shared by the parallel parent's guard 7
        analog (a 'Skipped' result with an exception is not a failure) and its
        guard 8 analog (the exception prints as a warning instead).
    #>
    param([Parameter(Mandatory = $true)][string] $SuitePath)

    $allowAllSkippedPattern = '(?m)^[ \t]*#[ \t]*omp-pester:[ \t]*allow-all-skipped[ \t]+(\S[^\r\n]*?)[ \t]*\r?$'
    try {
        $exception = [regex]::Match([System.IO.File]::ReadAllText($SuitePath), $allowAllSkippedPattern)
    }
    catch {
        return ''
    }
    if ($exception -and $exception.Success) {
        return $exception.Groups[1].Value.Trim()
    }
    return ''
}

function Initialize-PesterRegistryRoot {
    <#
    .SYNOPSIS
        Creates HKCU\Software\Pester before parallel children start.
    .DESCRIPTION
        Pester's TestRegistry plugin creates that key with Test-Path followed
        by New-Item. On a fresh machine (every hosted CI runner) children that
        reach it together race, and each loser fails its whole first suite
        with "A key in this path already exists" (scheduled CI runs on
        2026-12-21 and 2026-12-28). CreateSubKey opens or creates atomically
        and never deletes existing content, so it is safe to repeat.
    #>
    param([Parameter(Mandatory = $false)][string] $SubKey = 'Software\Pester')

    if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT) {
        return
    }
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($SubKey)
    if ($null -eq $key) {
        throw "Could not create or open the registry key 'HKCU\$SubKey'."
    }
    $key.Dispose()
}

function Write-PesterChildLogTail {
    <#
    .SYNOPSIS
        Prints the last MaxLines lines of a failed child's captured stdout log
        (plus its stderr capture when non-empty) into the parent output, so
        the failure reason survives on CI where the TEMP log files are gone.
        Each child prints at most once per run: callers share one $Printed
        hashtable keyed by child index.
    #>
    param(
        [Parameter(Mandatory = $true)][int] $ChildIndex,
        [Parameter(Mandatory = $true)][string] $LogFile,
        [Parameter(Mandatory = $true)][string] $ErrFile,
        [Parameter(Mandatory = $true)][string[]] $SuiteNames,
        [Parameter(Mandatory = $true)][hashtable] $Printed,
        [Parameter(Mandatory = $false)][int] $MaxLines = 300
    )

    if ($Printed.ContainsKey($ChildIndex)) {
        return
    }
    $Printed[$ChildIndex] = $true
    Write-Host ("===== child " + $ChildIndex + " log (" + ($SuiteNames -join ', ') + "), last " + $MaxLines + " lines: " + $LogFile + " =====")
    try {
        if (Test-Path -LiteralPath $LogFile -PathType Leaf) {
            $lines = [System.IO.File]::ReadAllLines($LogFile)
            $first = [Math]::Max(0, $lines.Length - $MaxLines)
            # An early suite's failure scrolls out of the tail when many green
            # suites follow it, so print those failure blocks first.
            $budget = $MaxLines
            $blockEnd = -1
            for ($n = 0; $n -lt $first -and $budget -gt 0; $n++) {
                if ($lines[$n] -match '^(?:##\[error\]|::error::|\x1b\[[0-9;]*m|\s)*\[-\]') {
                    if ($blockEnd -lt 0) {
                        Write-Host "----- failures before the tail -----"
                    }
                    $blockEnd = $n + 20
                }
                if ($n -le $blockEnd) {
                    Write-Host $lines[$n]
                    $budget--
                }
            }
            if ($blockEnd -ge 0) {
                Write-Host "----- tail -----"
            }
            for ($n = $first; $n -lt $lines.Length; $n++) {
                Write-Host $lines[$n]
            }
        }
        else {
            Write-Host ("(no stdout log captured: file not found: " + $LogFile + ")")
        }
    }
    catch {
        Write-Host ("(could not read child log " + $LogFile + ": " + $_.Exception.Message + ")")
    }
    try {
        if ((Test-Path -LiteralPath $ErrFile -PathType Leaf) -and ((Get-Item -LiteralPath $ErrFile).Length -gt 0)) {
            Write-Host ("----- child " + $ChildIndex + " stderr (" + $ErrFile + ") -----")
            $errLines = [System.IO.File]::ReadAllLines($ErrFile)
            $errFirst = [Math]::Max(0, $errLines.Length - $MaxLines)
            for ($n = $errFirst; $n -lt $errLines.Length; $n++) {
                Write-Host $errLines[$n]
            }
        }
    }
    catch {
        Write-Host ("(could not read child stderr log " + $ErrFile + ": " + $_.Exception.Message + ")")
    }
    Write-Host ("===== end child " + $ChildIndex + " log =====")
}

function Stop-PesterChildTree {
    <#
    .SYNOPSIS
        Kills a child process and its whole process tree, hidden. Windows
        PowerShell 5.1 / .NET Framework has no Process.Kill($true), so the
        tree kill goes through taskkill /T /F started hidden
        (CreateNoWindow), the same on both engines.
    #>
    param([Parameter(Mandatory = $true)][System.Diagnostics.Process] $Child)

    # Pin process handles before taskkill. If the root exits during the
    # snapshot, taskkill cannot walk its tree. Reject reused parent PIDs
    # and processes started after the snapshot.
    $targets = @($Child)
    try {
        $cutoff = [DateTime]::UtcNow
        $rows = Get-CimInstance Win32_Process -Property ProcessId,ParentProcessId -OperationTimeoutSec 5 -ErrorAction Stop
        $byParent = $rows | Group-Object -Property ParentProcessId -AsHashTable -AsString
        for ($n = 0; $n -lt $targets.Count; $n++) {
            $parent = $targets[$n]
            foreach ($row in $byParent[[string]$parent.Id]) {
                try {
                    $descendant = [System.Diagnostics.Process]::GetProcessById($row.ProcessId)
                    $null = $descendant.Handle
                    if ($descendant.StartTime -ge $parent.StartTime -and $descendant.StartTime.ToUniversalTime() -le $cutoff) {
                        $targets += $descendant
                    }
                    else { $descendant.Dispose() }
                }
                catch [System.ArgumentException] { } # Already gone.
                catch { Write-Host ("Cannot inspect descendant: " + $_.Exception.Message) }
            }
        }
    }
    catch { Write-Host ("Cannot snapshot child tree: " + $_.Exception.Message) }

    try {
        if (-not $Child.HasExited) {
            $info = New-Object System.Diagnostics.ProcessStartInfo
            $info.FileName = Join-Path $env:SystemRoot 'System32\taskkill.exe'
            $info.Arguments = '/T /F /PID ' + $Child.Id
            $info.UseShellExecute = $false
            $info.CreateNoWindow = $true
            $killer = [System.Diagnostics.Process]::Start($info)
            try {
                if (-not $killer.WaitForExit(10000)) {
                    Write-Host 'taskkill timed out'
                    $killer.Kill()
                }
                elseif ($killer.ExitCode -ne 0) { Write-Host ("taskkill exit code " + $killer.ExitCode) }
            }
            finally { $killer.Dispose() }
        }
    }
    catch { Write-Host ("Child tree kill failed: " + $_.Exception.Message) }

    foreach ($target in $targets) {
        try {
            if (-not $target.HasExited) { $target.Kill() }
        }
        catch { Write-Host ("Cannot kill PID " + $target.Id + ": " + $_.Exception.Message) }
    }
    foreach ($target in $targets) {
        try {
            if (-not $target.WaitForExit(5000)) { Write-Host ("PID still running: " + $target.Id) }
            if ($target -ne $Child) { $target.Dispose() }
        }
        catch { Write-Host ("Cannot finish PID " + $target.Id + ": " + $_.Exception.Message) }
    }
}

function Start-PesterChildCapture {
    param($Reader, [string] $Path)

    # A one-byte FileStream buffer disables coalescing even on Framework.
    # CopyToAsync drains short pipe reads immediately without a PS runspace.
    try {
        $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite, 1, $true)
    }
    catch {
        Write-Host ("Cannot open " + $Path + ": " + $_.Exception.Message)
        $stream = [IO.Stream]::Null
    }
    return @{ Stream = $stream; Task = $Reader.BaseStream.CopyToAsync($stream, 16384); Path = $Path }
}

function Close-PesterChildCapture {
    param($Capture)
    try {
        if (-not $Capture.Task.Wait(5000)) { Write-Host ("Drain timed out: " + $Capture.Path) }
    }
    catch { Write-Host ("Cannot drain " + $Capture.Path + ": " + $_.Exception.Message) }
    try { $Capture.Stream.Dispose() }
    catch { Write-Host ("Cannot close " + $Capture.Path + ": " + $_.Exception.Message) }
}

function Invoke-PesterParallelParent {
    <#
    .SYNOPSIS
        Fans the inventoried suites out across hidden child processes
        under the same engine as this process, merges their result files,
        and applies every gate guard over the COMBINED result. A child that
        is still running ChildTimeoutSeconds after its own start is killed
        with its whole process tree and fails the run. Returns 0 on green,
        1 on red.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $TestsPath,
        [Parameter(Mandatory = $true)][System.IO.FileInfo[]] $SuiteFiles,
        [Parameter(Mandatory = $true)][int] $MaxParallel,
        [Parameter(Mandatory = $true)][string] $RunnerPath,
        [Parameter(Mandatory = $true)][int] $ChildTimeoutSeconds
    )

    $groupCount = [Math]::Min($MaxParallel, $SuiteFiles.Count)
    $suitePaths = @($SuiteFiles | ForEach-Object { $_.FullName })
    $groups = Get-PesterParallelGroups -SuitePaths $suitePaths -GroupCount $groupCount

    Write-Host ("Parallel plan: " + $suitePaths.Count + " suite(s) in " + $groups.Count + " hidden child process(es).")
    for ($i = 0; $i -lt $groups.Count; $i++) {
        Write-Host ("  Child " + $i + ": " + $groups[$i].Paths.Count + " suite(s), estimated " + $groups[$i].Load + " s.")
    }

    # Run state lives under TEMP, never under the repository tree: the gate
    # measures the tree, and a log or result file inside it would dirty what
    # the inventory counts. Kept on failure for diagnosis, removed on green.
    $runDir = Join-Path ([System.IO.Path]::GetTempPath()) ('omp-pester-parallel-' + [Guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $runDir -Force

    Initialize-PesterRegistryRoot

    # Children are System.Diagnostics.Process instances, not Start-Process:
    # Start-Process -PassThru with -RedirectStandardOutput leaves ExitCode
    # empty on Windows PowerShell 5.1 (measured 2026-12-19: a child exiting 3
    # reads back with no code, while the same child without redirection reads
    # 3), and the exit code is exactly how a killed child is told apart from a
    # clean one. The shape below mirrors Get-GitWorkTreeFileList in
    # pester-bootstrap.ps1: CreateNoWindow (hidden, never a visible console),
    # UTF-8 pipes, both streams drained asynchronously from the start so a
    # verbose child can never fill a pipe and block, then WaitForExit.
    $wallClock = [System.Diagnostics.Stopwatch]::StartNew()
    $procs = @()
    $childStarts = @()
    $captures = @()
    $resultFiles = @()
    $logFiles = @()
    $errFiles = @()
    for ($i = 0; $i -lt $groups.Count; $i++) {
        $groupFile = Join-Path $runDir ('group-' + $i + '.txt')
        [System.IO.File]::WriteAllLines($groupFile, $groups[$i].Paths, [System.Text.UTF8Encoding]::new($false))
        $resultFile = Join-Path $runDir ('result-' + $i + '.json')
        $resultFiles += $resultFile
        $logFile = Join-Path $runDir ('child-' + $i + '.log')
        $logFiles += $logFile
        $errFile = Join-Path $runDir ('child-' + $i + '.err.log')
        $errFiles += $errFile
        # One pre-quoted argument string: every value here is generated, never
        # user input, and TEMP paths cannot hold a double quote.
        $childArgs = '-NoProfile -NonInteractive -File "' + $RunnerPath + '" -ChildMode -ChildTestsPath "' + $TestsPath + '" -ChildGroupFile "' + $groupFile + '" -ChildResultFile "' + $resultFile + '"'
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        # Same engine executable as this parent process -- never a hard-coded
        # powershell.exe, which broke suites that need PowerShell 7 (measured
        # 2026-12-19: 98 of 200 ODVGateway tests failed under 5.1 children
        # while the same suites passed 211/211 under pwsh).
        $startInfo.FileName = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        $startInfo.Arguments = $childArgs
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
        $startInfo.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
        # Expose the path for live readers. Only the parent writes it.
        $startInfo.EnvironmentVariables['OMP_CHILD_LOG_FILE'] = $logFile
        $child = [System.Diagnostics.Process]::Start($startInfo)
        $procs += $child
        $childStarts += $wallClock.Elapsed
        $captures += Start-PesterChildCapture $child.StandardOutput $logFile
        $captures += Start-PesterChildCapture $child.StandardError $errFile
    }
    # Both output streams are already draining on threadpool tasks from the
    # start, so a verbose child can never fill a pipe and block, and no
    # PowerShell event handlers are needed. One deadline per child, measured
    # from its own start: the parent polls instead of waiting on one child
    # at a time with no limit, so a hung suite blocks its child only, never
    # the gate. Over-limit children are killed with their whole process tree
    # (hidden taskkill /T /F) while the others keep running.
    $exitCodes = @()
    $timedOutChildren = @()
    for ($i = 0; $i -lt $procs.Count; $i++) {
        $exitCodes += 0
        $timedOutChildren += $false
    }
    $pending = @()
    for ($i = 0; $i -lt $procs.Count; $i++) {
        $pending += $i
    }
    while ($pending.Count -gt 0) {
        $stillPending = @()
        foreach ($i in $pending) {
            $expired = ($wallClock.Elapsed - $childStarts[$i]).TotalSeconds -ge $ChildTimeoutSeconds
            # Observe liveness AFTER sampling the clock so a completed
            # result wins the race with a deadline crossing.
            if (-not $procs[$i].HasExited) {
                if (-not $expired) {
                    $stillPending += $i
                    continue
                }
                $timedOutChildren[$i] = $true
                $names = ($groups[$i].Paths | ForEach-Object { [IO.Path]::GetFileName($_) }) -join ', '
                Write-Host ("GATE FAIL: parallel child $i exceeded the per-child time limit of $ChildTimeoutSeconds s; assigned suites: $names. See " + $logFiles[$i]) -ForegroundColor Red
                try { Stop-PesterChildTree -Child $procs[$i] }
                catch { Write-Host ("Child cleanup failed: " + $_.Exception.Message) }
            }
            $exitCodes[$i] = -1
            try {
                if ($procs[$i].HasExited) { $exitCodes[$i] = $procs[$i].ExitCode }
            }
            catch { Write-Host ("Cannot read exit code: " + $_.Exception.Message) }
        }
        $pending = $stillPending
        if ($pending.Count -gt 0) {
            Start-Sleep -Milliseconds 500
        }
    }
    # Finish logging only after all child deadlines have been handled.
    foreach ($capture in $captures) { Close-PesterChildCapture $capture }
    foreach ($proc in $procs) {
        try { $proc.Dispose() }
        catch { Write-Host ("Cannot dispose child: " + $_.Exception.Message) }
    }
    $wallClock.Stop()

    $red = $false
    # Children whose captured log was already printed into this output.
    $printedChildLogs = @{}
    $allEntries = @()
    for ($i = 0; $i -lt $groups.Count; $i++) {
        if ($timedOutChildren[$i]) {
            Write-PesterChildLogTail -ChildIndex $i -LogFile $logFiles[$i] -ErrFile $errFiles[$i] -SuiteNames @($groups[$i].Paths | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -Printed $printedChildLogs
            $red = $true
            continue
        }
        # A crashed or killed child fails the gate, however its exit code
        # reads: a missing result is never treated as zero failures.
        if ($exitCodes[$i] -ne 0) {
            Write-Host ("GATE FAIL: parallel child " + $i + " (" + $groups[$i].Paths.Count + " suite(s)) exited with code " + $exitCodes[$i] + "; its suites were not measured. See " + $logFiles[$i] + ".") -ForegroundColor Red
            Write-PesterChildLogTail -ChildIndex $i -LogFile $logFiles[$i] -ErrFile $errFiles[$i] -SuiteNames @($groups[$i].Paths | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -Printed $printedChildLogs
            $red = $true
        }
        $childResult = $null
        try {
            $childText = [System.IO.File]::ReadAllText($resultFiles[$i])
            $childResult = $childText | ConvertFrom-Json
        }
        catch {
            $childResult = $null
        }
        if ($null -eq $childResult -or $childResult.version -ne 1 -or
            $childResult.pesterVersion -ne $script:RequiredPesterVersion -or
            $childResult.moduleBase -ne $pesterModulePath -or
            $childResult.dllVersion -ne ($script:RequiredPesterVersion + '.0') -or
            $childResult.suites -isnot [array] -or $childResult.suites.Count -ne $groups[$i].Paths.Count -or
            $null -eq $childResult.failedCount -or -not $childResult.overall) {
            Write-Host ("GATE FAIL: parallel child " + $i + " left a missing or partial result file (" + $resultFiles[$i] + "); its suites were not measured. See " + $logFiles[$i] + ".") -ForegroundColor Red
            Write-PesterChildLogTail -ChildIndex $i -LogFile $logFiles[$i] -ErrFile $errFiles[$i] -SuiteNames @($groups[$i].Paths | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -Printed $printedChildLogs
            $red = $true
            continue
        }
        if ($childResult.overall -ne 'Passed' -or $childResult.failedCount -ne 0) {
            Write-Host "GATE FAIL: parallel child $i overall Pester result '$($childResult.overall)', FailedCount $($childResult.failedCount). See $($logFiles[$i])." -ForegroundColor Red
            Write-PesterChildLogTail -ChildIndex $i -LogFile $logFiles[$i] -ErrFile $errFiles[$i] -SuiteNames @($groups[$i].Paths | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -Printed $printedChildLogs
            $red = $true
        }
        foreach ($entry in $childResult.suites) {
            $invalidCounts = @('passed', 'failed', 'skipped', 'notRun', 'total' | Where-Object {
                ($entry.$_ -isnot [int] -and $entry.$_ -isnot [long]) -or $entry.$_ -lt 0
            })
            if ($invalidCounts.Count -or -not $entry.path -or -not $entry.result -or $null -eq $entry.seconds -or
                ($entry.passed + $entry.failed + $entry.skipped + $entry.notRun) -ne $entry.total) {
                Write-Host "GATE FAIL: parallel child $i reported a partial suite result. See $($resultFiles[$i])." -ForegroundColor Red
                Write-PesterChildLogTail -ChildIndex $i -LogFile $logFiles[$i] -ErrFile $errFiles[$i] -SuiteNames @($groups[$i].Paths | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -Printed $printedChildLogs
                $red = $true
                continue
            }
            if (@($groups[$i].Paths | Where-Object { $_ -ieq [string]$entry.path }).Count -eq 0) {
                Write-Host ("GATE FAIL: parallel child " + $i + " reported an unassigned suite '" + $entry.path + "'; the result file cannot be trusted (" + $resultFiles[$i] + ").") -ForegroundColor Red
                Write-PesterChildLogTail -ChildIndex $i -LogFile $logFiles[$i] -ErrFile $errFiles[$i] -SuiteNames @($groups[$i].Paths | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -Printed $printedChildLogs
                $red = $true
                continue
            }
            $entry | Add-Member -NotePropertyName 'child' -NotePropertyValue $i
            $allEntries += $entry
        }
        $reportedPaths = @($childResult.suites | ForEach-Object { [string]$_.path })
        foreach ($assignedPath in $groups[$i].Paths) {
            if ($reportedPaths -notcontains $assignedPath) {
                Write-Host ("GATE FAIL: parallel child " + $i + " never reported its assigned suite '" + $assignedPath + "' (crashed or killed mid-run). See " + $logFiles[$i] + ".") -ForegroundColor Red
                Write-PesterChildLogTail -ChildIndex $i -LogFile $logFiles[$i] -ErrFile $errFiles[$i] -SuiteNames @($groups[$i].Paths | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -Printed $printedChildLogs
                $red = $true
            }
        }
    }

    # Guard 7 analog: every suite's own result must be 'Passed' -- covers a
    # container that failed before or during its run, per suite. A suite whose
    # result is 'Skipped' and whose file carries the allow-all-skipped
    # exception is not a failure here; guard 8 below reports it as a warning,
    # exactly like the sequential overall-'Passed' run does.
    foreach ($entry in $allEntries) {
        if ($entry.result -eq 'Passed') {
            continue
        }
        if ($entry.result -eq 'Skipped' -and [string]$entry.path -ne '' -and (Test-PesterAllowAllSkipped -SuitePath ([string]$entry.path)) -ne '') {
            continue
        }
        Write-Host "GATE FAIL: suite '$($entry.path)' did not pass (result '$($entry.result)'); child $($entry.child), see $($logFiles[$entry.child])." -ForegroundColor Red
        Write-PesterChildLogTail -ChildIndex $entry.child -LogFile $logFiles[$entry.child] -ErrFile $errFiles[$entry.child] -SuiteNames @($groups[$entry.child].Paths | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -Printed $printedChildLogs
        $red = $true
    }

    $passedTotal = 0
    $failedTotal = 0
    $skippedTotal = 0
    $notRunTotal = 0
    $totalTotal = 0
    $secondsSum = 0
    foreach ($entry in $allEntries) {
        $passedTotal += [int]$entry.passed
        $failedTotal += [int]$entry.failed
        $skippedTotal += [int]$entry.skipped
        $notRunTotal += [int]$entry.notRun
        $totalTotal += [int]$entry.total
        $secondsSum += [double]$entry.seconds
    }
    if ($passedTotal -eq 0) {
        Write-Host "GATE FAIL: Pester ran 0 passing tests. A green exit from zero assertions proves nothing." -ForegroundColor Red
        $red = $true
    }

    # Guard 5 analog: the containers that ran are exactly the suite files
    # found, by path, across all children.
    $ranPaths = @($allEntries | ForEach-Object { $_.path })
    $inventoryPaths = @($suitePaths)
    $notRun = @($inventoryPaths | Where-Object { $ranPaths -notcontains $_ })
    $unexpected = @($ranPaths | Where-Object { $inventoryPaths -notcontains $_ })
    if ($notRun.Count -gt 0 -or $unexpected.Count -gt 0 -or $ranPaths.Count -ne $inventoryPaths.Count) {
        Write-Host "GATE FAIL: $($inventoryPaths.Count) suite file(s) match *.Tests.ps1 under $TestsPath, but $($ranPaths.Count) container(s) ran across $($groups.Count) child process(es)." -ForegroundColor Red
        foreach ($missingPath in $notRun) {
            for ($c = 0; $c -lt $groups.Count; $c++) {
                if (@($groups[$c].Paths | Where-Object { $_ -ieq $missingPath }).Count -gt 0) {
                    Write-PesterChildLogTail -ChildIndex $c -LogFile $logFiles[$c] -ErrFile $errFiles[$c] -SuiteNames @($groups[$c].Paths | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -Printed $printedChildLogs
                }
            }
        }
        foreach ($path in $notRun) {
            Write-Host "  - found but did not run: $path" -ForegroundColor Red
        }
        foreach ($path in $unexpected) {
            Write-Host "  - ran but was not found: $path" -ForegroundColor Red
        }
        $red = $true
    }

    # Guard 6 analog: every container ran at least one test.
    $emptySuites = @($allEntries | Where-Object { [int]$_.total -eq 0 })
    if ($emptySuites.Count -gt 0) {
        Write-Host "GATE FAIL: $($emptySuites.Count) suite file(s) ran zero tests (an emptied Describe, or tests removed or renamed away):" -ForegroundColor Red
        foreach ($entry in $emptySuites) {
            Write-PesterChildLogTail -ChildIndex $entry.child -LogFile $logFiles[$entry.child] -ErrFile $errFiles[$entry.child] -SuiteNames @($groups[$entry.child].Paths | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -Printed $printedChildLogs
            Write-Host "  - $($entry.path)" -ForegroundColor Red
        }
        $red = $true
    }

    # Guard 8 analog: every container passed at least one test, unless the
    # suite file carries the explicit exception with a reason.
    $unprovenSuites = @()
    foreach ($entry in $allEntries) {
        if ([int]$entry.passed -gt 0) {
            continue
        }
        $reason = Test-PesterAllowAllSkipped -SuitePath ([string]$entry.path)
        if ($reason -ne '') {
            Write-Host ("WARNING: " + $entry.path + " passed no test (skipped: " + $entry.skipped + "); allowed by its omp-pester: allow-all-skipped exception: " + $reason) -ForegroundColor Yellow
            continue
        }
        $unprovenSuites += $entry
    }
    if ($unprovenSuites.Count -gt 0) {
        Write-Host "GATE FAIL: $($unprovenSuites.Count) suite file(s) passed no test (every test skipped or not run):" -ForegroundColor Red
        foreach ($entry in $unprovenSuites) {
            Write-PesterChildLogTail -ChildIndex $entry.child -LogFile $logFiles[$entry.child] -ErrFile $errFiles[$entry.child] -SuiteNames @($groups[$entry.child].Paths | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -Printed $printedChildLogs
            Write-Host "  - $($entry.path) (skipped: $($entry.skipped), not run: $($entry.notRun))" -ForegroundColor Red
        }
        Write-Host "Make the suite run a test here, or add '# omp-pester: allow-all-skipped <reason>' to the suite file when skipping everything is correct in some environment." -ForegroundColor Red
        $red = $true
    }

    Write-Host 'Suite durations (seconds, per suite file):'
    foreach ($entry in @($allEntries | Sort-Object -Property path)) {
        Write-Host ('  ' + [System.IO.Path]::GetFileName([string]$entry.path) + ': ' + $entry.seconds + ' s (child ' + $entry.child + ', ' + $entry.result + ')')
    }
    Write-Host ("Suites: " + $suitePaths.Count + "; Passed: " + $passedTotal + "; Failed: " + $failedTotal + "; Skipped: " + $skippedTotal + "; NotRun: " + $notRunTotal + "; Total: " + $totalTotal)
    $wallSeconds = [Math]::Round($wallClock.Elapsed.TotalSeconds, 1)
    $sumSeconds = [Math]::Round($secondsSum, 1)
    Write-Host ("Suite time (sum): " + $sumSeconds + " s; Wall clock: " + $wallSeconds + " s; Children: " + $groups.Count)

    if ($failedTotal -gt 0) {
        Write-Host "GATE FAIL: Pester reported $failedTotal failed test(s)." -ForegroundColor Red
        $red = $true
    }
    if ($red) {
        return 1
    }
    try {
        Remove-Item -LiteralPath $runDir -Recurse -Force -ErrorAction Stop
    }
    catch {
        Write-Warning ("Parallel run directory could not be removed: $runDir ($($_.Exception.Message))")
    }
    return 0
}

# Child entry point: the parent invokes this script with -ChildMode for one
# suite group. Dispatched here, after the function definitions above and
# before the parent's own pin, so a child never restores the module cache.
if ($ChildMode) {
    exit (Invoke-PesterParallelChild -TestsPath $ChildTestsPath -GroupFile $ChildGroupFile -ResultFile $ChildResultFile -RequiredVersion $script:RequiredPesterVersion)
}

if ($MaxParallel -lt 1) {
    $MaxParallel = 1
}
if ($ChildTimeoutSeconds -lt 1) {
    Write-Host "GATE FAIL: -ChildTimeoutSeconds must be a positive number of seconds (got $ChildTimeoutSeconds)." -ForegroundColor Red
    exit 1
}

# Guard 2: a Pester.dll of another version is already loaded in this process.
$conflict = Get-IncompatiblePesterAssembly -RequiredVersion $script:RequiredPesterVersion
if ($conflict) {
    Write-Host ('GATE FAIL: ' + (Get-IncompatiblePesterMessage -Conflict $conflict -RequiredVersion $script:RequiredPesterVersion)) -ForegroundColor Red
    exit 1
}

# Guard 1: exactly the pinned Pester, from the cache, by ModuleBase.
$pesterModulePath = Ensure-PinnedPester -RequiredVersion $script:RequiredPesterVersion -CacheRoot (Join-Path $repoRoot '.psmodules')
Import-Module (Join-Path $pesterModulePath 'Pester.psd1') -Force
$expectedModuleBase = [System.IO.Path]::GetFullPath($pesterModulePath).TrimEnd('\', '/')
$loadedPester = Get-Module -Name Pester | Where-Object {
    [System.IO.Path]::GetFullPath($_.ModuleBase).TrimEnd('\', '/') -ieq $expectedModuleBase
} | Select-Object -First 1
if (-not $loadedPester -or $loadedPester.Version.ToString() -ne $script:RequiredPesterVersion) {
    $loadedText = 'nothing'
    if ($loadedPester) {
        $loadedText = $loadedPester.Version.ToString()
    }
    Write-Host "GATE FAIL: expected Pester $script:RequiredPesterVersion from $pesterModulePath but loaded '$loadedText'." -ForegroundColor Red
    exit 1
}
$conflict = Get-IncompatiblePesterAssembly -RequiredVersion $script:RequiredPesterVersion
if ($conflict) {
    Write-Host ('GATE FAIL: after importing Pester ' + $script:RequiredPesterVersion + ', ' + $conflict + '; the pinned module would run on a foreign Pester.dll.') -ForegroundColor Red
    exit 1
}

$testsPath = $TestsPath
if ([string]::IsNullOrWhiteSpace($testsPath)) {
    $testsPath = Join-Path $repoRoot 'tests'
}
$testsPath = [System.IO.Path]::GetFullPath($testsPath)

# Guards 3 and 4: the inventory. Recursive, like Pester's discovery, and
# limited to files that belong to the repository (Get-PesterScriptInventory in
# pester-bootstrap.ps1): git-ignored files and bin/, obj/ and node_modules/ are
# not counted, hidden files are.
$inventory = Get-PesterScriptInventory -Path $testsPath
$scriptFiles = @($inventory.Files | ForEach-Object { New-Object System.IO.FileInfo($_) })
$inventorySource = 'git ls-files (tracked and untracked, not ignored)'
if ($inventory.Source -ne 'git') {
    $inventorySource = 'file system walk (no git work tree)'
}
Write-Host "Suite inventory: $($scriptFiles.Count) script(s) under $testsPath from $inventorySource; bin/, obj/ and node_modules/ are not counted."
$suiteFiles = @($scriptFiles | Where-Object { $_.Name -like '*.Tests.ps1' })
$strayFiles = @($scriptFiles | Where-Object { $_.Name -notlike '*.Tests.ps1' -and $_.Name -notlike '*.TestHelpers.ps1' })
if ($strayFiles.Count -gt 0) {
    Write-Host "GATE FAIL: $($strayFiles.Count) script(s) under $testsPath are neither a suite (*.Tests.ps1) nor a helper (*.TestHelpers.ps1), so Pester would silently skip them:" -ForegroundColor Red
    foreach ($stray in $strayFiles) {
        Write-Host "  - $($stray.FullName)" -ForegroundColor Red
    }
    Write-Host 'Rename a suite back to *.Tests.ps1, or a dot-sourced helper to *.TestHelpers.ps1.' -ForegroundColor Red
    exit 1
}
if ($suiteFiles.Count -eq 0) {
    Write-Host "GATE FAIL: no *.Tests.ps1 suite files under $testsPath." -ForegroundColor Red
    exit 1
}

if ($MaxParallel -gt 1 -and $suiteFiles.Count -gt 1) {
    exit (Invoke-PesterParallelParent -TestsPath $testsPath -SuiteFiles $suiteFiles -MaxParallel $MaxParallel -RunnerPath $PSCommandPath -ChildTimeoutSeconds $ChildTimeoutSeconds)
}

# Sequential mode (-MaxParallel 1, or a single suite): the historical behavior,
# one Invoke-Pester over the inventoried directory in this process.
# Exactly the inventoried suites run -- never a suite that only a directory
# scan would find, such as a *.Tests.ps1 copied into build output. Pester is
# given the directory (its own walk includes hidden files; a hidden file passed
# by path is "not found", measured with 6.1.0) and every other *.Tests.ps1 under
# it is excluded. ExcludePath is matched with -like, hence the escaping.
$inventoriedSuitePaths = @($suiteFiles | ForEach-Object { $_.FullName })
$excludedSuitePaths = @([System.IO.Directory]::GetFiles($testsPath, '*.ps1', [System.IO.SearchOption]::AllDirectories) |
    Where-Object { $_.EndsWith('.Tests.ps1', [System.StringComparison]::OrdinalIgnoreCase) -and $inventoriedSuitePaths -notcontains $_ } |
    ForEach-Object { [System.Management.Automation.WildcardPattern]::Escape($_) })
$wallClock = [System.Diagnostics.Stopwatch]::StartNew()
$results = Invoke-Pester -Path $testsPath -ExcludePath $excludedSuitePaths -PassThru
$wallClock.Stop()
$secondsSum = 0
Write-Host 'Suite durations (seconds, per suite file):'
foreach ($container in $results.Containers) {
    $seconds = [Math]::Round($container.Duration.TotalSeconds, 1)
    $secondsSum += $seconds
    Write-Host ('  ' + [System.IO.Path]::GetFileName([string]$container.Item) + ': ' + $seconds + ' s (' + $container.Result + ')')
}
Write-Host ('Suite time (sum): ' + [Math]::Round($secondsSum, 1) + ' s; Wall clock: ' + [Math]::Round($wallClock.Elapsed.TotalSeconds, 1) + ' s; Children: 0')

if ($results.Result -ne 'Passed') {
    Write-Host "GATE FAIL: overall Pester result is '$($results.Result)', not 'Passed' (a container failed before or during its run)." -ForegroundColor Red
    exit 1
}
if ($results.PassedCount -eq 0) {
    Write-Host "GATE FAIL: Pester ran 0 passing tests. A green exit from zero assertions proves nothing." -ForegroundColor Red
    exit 1
}

# Guard 5: the containers that ran are exactly the suite files found.
$ranPaths = @(@($results.Containers) | ForEach-Object {
    $item = $_.Item
    if ($item -is [System.IO.FileSystemInfo]) {
        $item.FullName
    }
    else {
        [System.IO.Path]::GetFullPath([string]$item)
    }
})
$suitePaths = @($suiteFiles | ForEach-Object { $_.FullName })
$notRun = @($suitePaths | Where-Object { $ranPaths -notcontains $_ })
$unexpected = @($ranPaths | Where-Object { $suitePaths -notcontains $_ })
if ($notRun.Count -gt 0 -or $unexpected.Count -gt 0 -or $ranPaths.Count -ne $suitePaths.Count) {
    Write-Host "GATE FAIL: $($suitePaths.Count) suite file(s) match *.Tests.ps1 under $testsPath, but $($ranPaths.Count) container(s) ran." -ForegroundColor Red
    foreach ($path in $notRun) {
        Write-Host "  - found but did not run: $path" -ForegroundColor Red
    }
    foreach ($path in $unexpected) {
        Write-Host "  - ran but was not found: $path" -ForegroundColor Red
    }
    exit 1
}

# Guard 6: every container ran at least one test.
$emptyContainers = @(@($results.Containers) | Where-Object { $_.TotalCount -eq 0 })
if ($emptyContainers.Count -gt 0) {
    Write-Host "GATE FAIL: $($emptyContainers.Count) suite file(s) ran zero tests (an emptied Describe, or tests removed or renamed away):" -ForegroundColor Red
    foreach ($container in $emptyContainers) {
        Write-Host "  - $($container.Item)" -ForegroundColor Red
    }
    exit 1
}

# Guard 8: every container passed at least one test. A suite whose every test
# was skipped proves nothing, and a passing test in ANOTHER suite used to carry
# the run to green. A suite that legitimately skips everything in some
# environment says so in its own file, with a reason, on a line of its own:
#   # omp-pester: allow-all-skipped <reason>
# and is then reported as a warning instead of failing the run.
# The optional \r keeps the marker working in a CRLF checkout: in multiline
# mode $ matches before \n only.
$allowAllSkippedPattern = '(?m)^[ \t]*#[ \t]*omp-pester:[ \t]*allow-all-skipped[ \t]+(\S[^\r\n]*?)[ \t]*\r?$'
$unprovenContainers = @()
foreach ($container in @($results.Containers)) {
    if ($container.PassedCount -gt 0) {
        continue
    }
    $containerPath = [string]$container.Item
    if ($container.Item -is [System.IO.FileSystemInfo]) {
        $containerPath = $container.Item.FullName
    }
    $exception = [regex]::Match([System.IO.File]::ReadAllText($containerPath), $allowAllSkippedPattern)
    if ($exception.Success) {
        Write-Host "WARNING: $containerPath passed no test (skipped: $($container.SkippedCount)); allowed by its omp-pester: allow-all-skipped exception: $($exception.Groups[1].Value.Trim())" -ForegroundColor Yellow
        continue
    }
    $unprovenContainers += $container
}
if ($unprovenContainers.Count -gt 0) {
    Write-Host "GATE FAIL: $($unprovenContainers.Count) suite file(s) passed no test (every test skipped or not run):" -ForegroundColor Red
    foreach ($container in $unprovenContainers) {
        Write-Host "  - $($container.Item) (skipped: $($container.SkippedCount), not run: $($container.NotRunCount))" -ForegroundColor Red
    }
    Write-Host "Make the suite run a test here, or add '# omp-pester: allow-all-skipped <reason>' to the suite file when skipping everything is correct in some environment." -ForegroundColor Red
    exit 1
}

if ($results.FailedCount -gt 0) {
    exit 1
}
exit 0
