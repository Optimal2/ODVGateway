# Run independently with Invoke-Pester -Path tests/scripts/LocalCiOffload.Tests.ps1.
Describe 'Local CI unit test offload' {
    BeforeAll {
        $root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $step = Join-Path $root 'scripts/local-ci-unit.ps1'
        . (Join-Path $root 'scripts/local-ci-telemetry.ps1')
        $trx = '<TestRun><Results><UnitTestResult testName="Suite.One" outcome="Passed"/></Results><ResultSummary><Counters total="1" executed="1"/></ResultSummary></TestRun>'
        function python {
            $calls.Add(@($args))
            Set-Variable -Scope 1 -Name LASTEXITCODE -Value $adapterExit
            if ($adapterExit) { return }
            $manifest | Set-Content -LiteralPath (Join-Path $dest 'offload.json') -Encoding UTF8
            $folder = New-Item -ItemType Directory -Path (Join-Path $dest 'offload/TestResults')
            if ($remoteTrx) { $remoteTrx | Set-Content -LiteralPath (Join-Path $folder $remoteName) }
            if ($extra) { $trx | Set-Content -LiteralPath (Join-Path $folder 'extra.trx') }
        }
        function dotnet {
            $calls.Add(@($args))
            if ($args -contains '--list-tests') {
                Set-Variable -Scope 1 -Name LASTEXITCODE -Value $discoveryExit
                return $listing
            }
            Set-Variable -Scope 1 -Name LASTEXITCODE -Value $localExit
            $null = New-Item -ItemType Directory -Path $dest -Force
            if ($localTrx) { $localTrx | Set-Content -LiteralPath (Join-Path $dest 'local-ci-unit.trx') }
        }
        function Invoke-Step {
            & $step -Root $root -Project 'example.csproj' -Configuration Release -ResultsDirectory $dest
        }
    }
    BeforeEach {
        $savedAdapter = $env:LOCAL_CI_OFFLOAD
        $savedActions = $env:GITHUB_ACTIONS
        $env:LOCAL_CI_OFFLOAD = 'fake adapter.py'
        Remove-Item Env:GITHUB_ACTIONS -ErrorAction SilentlyContinue
        $calls = [Collections.Generic.List[object]]::new()
        $dest = Join-Path $TestDrive "unit results $([guid]::NewGuid())"
        $adapterExit = $localExit = $discoveryExit = 0
        $remoteName = 'ODVGateway.Tests.trx'
        $extra = $false
        $remoteTrx = $trx
        $localTrx = $trx.Replace('Suite.One','Suite.Two')
        $listing = @('Build output','The following Tests are available:', '    Suite.One', '    Suite.Two')
        $manifest = '{"projects":{"ODVGateway.Tests":"Name~One|Name~Two Words"}}'
    }
    AfterEach {
        $env:LOCAL_CI_OFFLOAD = $savedAdapter
        $env:GITHUB_ACTIONS = $savedActions
    }

    It 'runs in full without calling the adapter for <_>' -ForEach 'unset','Actions' {
        if ($_ -eq 'unset') { Remove-Item Env:LOCAL_CI_OFFLOAD }
        else { $env:GITHUB_ACTIONS = 'true' }
        Invoke-Step
        $calls.Count | Should -Be 1
        $calls[0][0] | Should -Be 'test'
        $calls[0] | Should -Not -Contain '--filter'
    }
    It 'passes one filter argument and measures both result files' {
        Invoke-Step
        $calls.Count | Should -Be 3
        $calls[0] | Should -Be @('fake adapter.py', $root, $dest)
        $calls[1][-2] | Should -Be '--filter'
        $calls[1][-1] | Should -Be 'Name~One|Name~Two Words'
        $calls[2] | Should -Be @('test','example.csproj','--configuration','Release','--list-tests')
        (Get-LocalCiTrxCounters $dest unit).executed | Should -Be 2
    }
    It 'skips execution but discovers locally for an explicit empty filter' {
        $manifest = '{"projects":{"ODVGateway.Tests":""}}'
        $listing = $listing[0..2]
        Invoke-Step
        $calls.Count | Should -Be 2
        $calls[1] | Should -Contain '--list-tests'
        (Get-LocalCiTrxCounters $dest unit).executed | Should -Be 1
    }
    It 'runs in full for an omitted project or exit <_>' -ForEach 0,3 {
        $adapterExit = $_
        $manifest = '{"projects":{}}'
        Invoke-Step
        $calls.Count | Should -Be 2
        $calls[1][0] | Should -Be 'test'
        $calls[1] | Should -Not -Contain '--filter'
    }
    It 'fails without fallback for adapter exit <_>' -ForEach 4,1,5 {
        $adapterExit = $_
        { Invoke-Step } | Should -Throw "*adapter exited with code $adapterExit*"
        $calls.Count | Should -Be 1
    }
    It 'rejects invalid manifest <_>' -ForEach @(
        '{', '{}', '{"projects":[]}', '[{"projects":{}}]', '{"projects":{"Other":""}}',
        '{"projects":{"ODVGateway.Tests":null}}', '{"projects":{"ODVGateway.Tests":" "}}',
        '{"projects":{"ODVGateway.Tests":"A","ODVGateway.Tests":""}}'
    ) {
        $manifest = $_
        { Invoke-Step } | Should -Throw '*Invalid offload.json*'
    }
    It 'rejects remote file layout <_>' -ForEach 'missing','wrong name','extra' {
        switch ($_) {
            'missing' { $remoteTrx = $null }
            'wrong name' { $remoteName = 'Other.trx' }
            'extra' { $extra = $true }
        }
        { Invoke-Step } | Should -Throw '*Expected one remote ODVGateway.Tests TRX*'
    }
    It 'rejects invalid counts in <_>' -ForEach 'remote zero','local zero','remote total','local total' {
        $attribute = if ($_ -like '*zero') { 'executed' } else { 'total' }
        if ($_ -like 'remote*') { $remoteTrx = $remoteTrx.Replace("$attribute=`"1`"", "$attribute=`"0`"") }
        else { $localTrx = $localTrx.Replace("$attribute=`"1`"", "$attribute=`"0`"") }
        { Invoke-Step } | Should -Throw '*Invalid or zero execution count*'
    }
    It 'requires the local result' {
        $localTrx = $null
        { Invoke-Step } | Should -Throw '*local-ci-unit.trx*'
    }
    It 'propagates local failure despite valid results' {
        $localExit = 1
        { Invoke-Step } | Should -Throw '*dotnet test exited with code 1*'
    }
    It 'rejects discovery failure with plausible output' {
        $discoveryExit = 1
        { Invoke-Step } | Should -Throw '*discovery exited with code 1*'
    }
    It 'rejects unrecognized discovery output' {
        $listing = @('Suite.One')
        { Invoke-Step } | Should -Throw '*inventory heading*'
    }
    It 'rejects empty discovery' {
        $listing = @('The following Tests are available:', ' ')
        { Invoke-Step } | Should -Throw '*Empty unit test inventory*'
    }
    It 'names the missing case with <_>' -ForEach 'remote only','duplicate','skipped','wrong case','missing theory row' {
        switch ($_) {
            'remote only' { $manifest = '{"projects":{"ODVGateway.Tests":""}}' }
            'duplicate' { $localTrx = $remoteTrx }
            'skipped' { $localTrx = $localTrx.Replace('Passed','NotExecuted') }
            'wrong case' { $localTrx = $localTrx.Replace('Suite.Two','Suite.two') }
            'missing theory row' {
                $localTrx = $localTrx.Replace('Suite.Two','Suite.Two(n: 1)')
                $listing[3] = '    Suite.Two(n: 2)'
            }
        }
        { Invoke-Step } | Should -Throw "*Missing passing unit test results: $($listing[3].Trim())*"
    }
    It 'handles step 2 after <_>' -ForEach 'incomplete offload','complete offload','failed build' {
        # Exercise the actual caller without running the build, smoke or packaging steps.
        $scriptDir = Split-Path $step
        $caller = Get-Content (Join-Path $scriptDir 'local-ci.ps1') -Raw
        $body = ($caller -split '# Step 2: unit tests')[1] -split 'Write-StepResult'
        $repoRoot = $root
        $testProjectPath = 'example.csproj'
        $Configuration = 'Release'
        $overallPass = $true
        $step1Pass = $_ -ne 'failed build'
        $telemetrySuites = @()
        $localCiTrxRoot = $dest
        $unitTrxDir = $dest = Join-Path $localCiTrxRoot 'unit'
        $null = New-Item -ItemType Directory -Path $dest -Force
        $localTrx | Set-Content (Join-Path $dest 'local-ci-unit.trx')
        if ($_ -eq 'incomplete offload') { $manifest = '{"projects":{"ODVGateway.Tests":""}}' }
        . ([scriptblock]::Create($body[0]))
        if ($_ -eq 'failed build') {
            $calls.Count | Should -Be 0
            $telemetryTestStatus | Should -Be 'skipped'
            return
        }
        if ($_ -eq 'complete offload') {
            $step2Pass | Should -BeTrue
            $telemetryTestCount | Should -Be 2
            return
        }
        $step2Message | Should -BeLike '*Suite.Two*'
        $overallPass | Should -BeFalse
        $step2Pass | Should -BeFalse
        $telemetryTestStatus | Should -Be 'failed'
        $telemetryTestCount | Should -Be 1
    }
}
